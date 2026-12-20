// SPDX-License-Identifier: MPL-2.0
//! Settings — "Pocket Library": an editorial left column (mono eyebrow, large serif
//! heading, numbered section index) beside a quiet right column of compact, hairline-
//! separated setting rows, now drawn with CPUI 0.4 controls.
//!
//! CPUI draws the controls (`segmented`, `select`, `switch`, `slider`, `button`, `kbd`)
//! with `ui.theme()`, which is fixed at startup; the view calls `ui.set_theme(app.theme)`
//! at the start of every frame so Dark/Light and the accent apply to them too. Every
//! change is persisted with `Settings::save()` and pushed live through
//! `App::apply_settings()` (theme, language, fast-forward speed, audio and keymap) or
//! `App::rescan_library()` (folder list); `integer_scale` is read by the player paint on
//! the next frame, so pixel-perfect scaling applies as soon as the settings are saved.
//!
//! Key bindings are captured with Win32 `GetAsyncKeyState` through the shared
//! `crate::input::is_key_down` helper instead of CPUI's `Key` set: `Key` has no letter
//! or digit keys, and bindings are stored as `"x"`, `"enter"`, …. While a binding waits
//! for a key the view asks CPUI to repaint every frame and ignores held keys until every
//! bindable key has been released, so activating the binding with Space/Enter cannot
//! bind the activating key. Escape cancels. Only the button being rebound (and whether
//! its capture is armed) is view state; it lives in CPUI's `ui.local_mut` and drops when
//! the page is left. Everything else lives on `App`.

use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

use cpui::{
    Align, Color, FileDialog, FileDialogOutcome, FontKind, IconName, Place, Response, Style, Theme,
    Ui,
};

use crate::app::{App, Page, ToastKind};
use crate::i18n::{self, Language};
use crate::input;
use crate::settings::{
    GameButton, KeyMap, MAX_FAST_FORWARD_SPEED, MIN_FAST_FORWARD_SPEED, ThemeMode, pretty_key,
};

/// Native folder-picker key for "Add folder" (the result is polled at the top of [`ui`]).
const ADD_FOLDER_DIALOG: &str = "miyu-settings-add-folder";

/// Width of the editorial side column, the gutter beside it and the wide page padding.
const SIDE_W: f32 = 232.0;
const COLUMN_GAP: f32 = 56.0;
const PAGE_PAD_X: f32 = 40.0;
/// Below this window width the side column folds into a compact heading above the rows.
const COMPACT_BELOW: f32 = 1000.0;
/// Minimum panel width for a two-column, side-by-side setting row (label left, control right).
const ROW_INLINE_BELOW: f32 = 640.0;
/// Minimum panel width for the two-column key-binding grid.
const BINDINGS_TWO_COLS_BELOW: f32 = 600.0;

/// Mono folios printed at the right edge of every section header.
const FOLIOS: [&str; 5] = ["01 / 05", "02 / 05", "03 / 05", "04 / 05", "05 / 05"];
/// Section names, in the order shown in the side index and the scrolling panel.
const SECTION_TITLES: [&str; 5] = ["Appearance", "Audio", "Controls", "Library", "About"];
/// Buttons in the key-binding editor, in the order they are read as five rows of two.
const BINDING_ORDER: [GameButton; 10] = [
    GameButton::Up,
    GameButton::Down,
    GameButton::Left,
    GameButton::Right,
    GameButton::A,
    GameButton::B,
    GameButton::L,
    GameButton::R,
    GameButton::Start,
    GameButton::Select,
];
/// Player shortcuts that are fixed for now: the worker samples Win32 keys directly.
const SHORTCUTS: [(&str, &str); 6] = [
    ("Space", "Pause / resume"),
    ("Tab", "Fast-forward while held"),
    ("F", "Fast-forward"),
    ("F11", "Fullscreen"),
    ("O", "Overlay"),
    ("Esc", "Back"),
];
/// Fixed width of the right-aligned monospace values in About.
const META_W: f32 = 250.0;

/// View-transient Settings state, kept in `ui.local_mut` so it drops with the page.
#[derive(Clone, Debug, Default)]
struct SettingsViewState {
    /// The button whose binding row waits for the next key, if any.
    rebind: Option<GameButton>,
    /// False until every bindable key has been released after rebind began; keeps the
    /// click or Enter/Space that started the capture from binding itself.
    capture_armed: bool,
}

/// Declares the Settings page for one CPUI frame.
pub fn ui(app: &mut App, ui: &mut Ui<'_>) {
    let now = Instant::now();
    // CPUI built-in widgets read `ui.theme()`, fixed at startup; follow the app theme so
    // Dark/Light and the accent apply to them as well as to the colours passed explicitly.
    ui.set_theme(app.theme);
    handle_folder_dialog(app, ui, now);

    // CPUI's `local_mut` borrows the whole `Ui` for its closure, so copy the small view
    // state out with `local`, mutate it while rendering, and write it back at the end.
    let mut state: SettingsViewState = ui.local("settings-state", SettingsViewState::default);
    poll_rebind(app, ui, &mut state, now);
    ui.column()
        .fill()
        .bg(crate::theme::canvas_color(&app.settings))
        .children(|ui| {
            top_bar(app, ui);
            ui.scroll().fill().children(|ui| {
                page_body(app, ui, &mut state, now);
            });
        });
    toast_overlay(app, ui);
    ui.local_mut("settings-state", SettingsViewState::default, |slot| {
        *slot = state;
    });
}

// ---------------------------------------------------------------------------------------
// Page chrome: brand, page navigation, editorial column and scrolling panel
// ---------------------------------------------------------------------------------------

/// Top strip: the Miyu wordmark on the left, page tabs on the right, and a hairline below.
fn top_bar(app: &mut App, ui: &mut Ui<'_>) {
    let t = app.theme;
    let lang = app.lang;
    let (win_w, _) = ui.window_size();
    let compact = win_w < COMPACT_BELOW;
    let pad = if compact { 24.0 } else { PAGE_PAD_X };
    ui.column().w_fill().children(|ui| {
        ui.row()
            .w_fill()
            .items_center()
            .justify_between()
            .gap(16.0)
            .px(pad)
            .py(13.0)
            .children(|ui| {
                ui.row().gap(9.0).items_center().children(|ui| {
                    ui.container(Style::row().size(8.0, 8.0).rounded(8.0).bg(t.accent));
                    ui.text("Miyu")
                        .text_size(19.0)
                        .font(FontKind::Custom(0))
                        .text_color(t.foreground);
                    if win_w >= 620.0 {
                        ui.text("POCKET LIBRARY")
                            .mono()
                            .text_size(9.0)
                            .letter_spacing(1.0)
                            .text_color(t.muted_foreground);
                    }
                });
                ui.row().gap(4.0).items_center().children(|ui| {
                    for (page, label, icon) in [
                        (Page::Home, lang.t("Home"), IconName::Home),
                        (Page::Library, lang.t("Library"), IconName::FolderOpen),
                        (Page::Settings, lang.t("Settings"), IconName::Settings),
                    ] {
                        let active = page == app.page;
                        let element = if active {
                            ui.button(label).icon(icon).small().primary()
                        } else {
                            ui.button(label).icon(icon).small().ghost()
                        };
                        if !active && element.clicked() {
                            app.set_page(page);
                            ui.request_repaint();
                        }
                    }
                });
            });
        ui.container(Style::default().w_fill().h(1.0).bg(t.border));
    });
}

/// Scrolling content: compact heading (narrow windows) or the editorial side column, beside
/// the five sections. The side index jumps by handing `scroll_into_view` a section response.
fn page_body(app: &mut App, ui: &mut Ui<'_>, state: &mut SettingsViewState, now: Instant) {
    let (win_w, _) = ui.window_size();
    let compact = win_w < COMPACT_BELOW;
    let pad = if compact { 24.0 } else { PAGE_PAD_X };
    ui.column()
        .w_fill()
        .px(pad)
        .pt(if compact { 18.0 } else { 26.0 })
        .pb(40.0)
        .children(|ui| {
            let mut jump: Option<usize> = None;
            if compact {
                compact_header(app, ui);
            }
            ui.row()
                .w_fill()
                .gap(if compact { 0.0 } else { COLUMN_GAP })
                .items_start()
                .children(|ui| {
                    if !compact {
                        side_column(app, ui, &mut jump);
                    }
                    ui.column().w_fill().min_w(0.0).children(|ui| {
                        let responses = sections(app, ui, state, now);
                        if let Some(target) = jump
                            && let Some(response) = responses.get(target)
                        {
                            ui.scroll_into_view(response);
                        }
                    });
                });
        });
}

/// Editorial left column: eyebrow, serif heading, intro, numbered index and colophon.
fn side_column(app: &App, ui: &mut Ui<'_>, jump: &mut Option<usize>) {
    let t = app.theme;
    let lang = app.lang;
    ui.column().w(SIDE_W).children(|ui| {
        ui.text(format!("MIYU DESKTOP · v{}", env!("CARGO_PKG_VERSION")))
            .mono()
            .text_size(9.5)
            .letter_spacing(0.8)
            .text_color(t.muted_foreground);
        ui.column().w_fill().gap(8.0).pt(8.0).children(|ui| {
            let heading = lang.t("Settings");
            if heading.is_ascii() {
                ui.text(heading)
                    .text_size(62.0)
                    .line_height(64.0)
                    .font(FontKind::Custom(0))
                    .text_color(t.foreground);
            } else {
                ui.text(heading)
                    .text_size(42.0)
                    .line_height(50.0)
                    .font_semibold()
                    .text_color(t.foreground);
            }
            ui.text(lang.t("Make Miyu feel like yours. Changes save automatically."))
                .text_size(12.5)
                .line_height(19.0)
                .text_color(t.muted_foreground)
                .w_fill();
        });
        ui.column().w_fill().gap(2.0).pt(28.0).children(|ui| {
            for (index, title) in SECTION_TITLES.iter().enumerate() {
                let label = format!("{:02}   {}", index + 1, lang.t(title));
                if ui.button(label).ghost().small().clicked() {
                    *jump = Some(index);
                }
            }
        });
        ui.column().w_fill().gap(6.0).pt(24.0).children(|ui| {
            ui.container(Style::default().w(18.0).h(1.0).bg(t.border_strong));
            ui.text(format!("CPUI 0.4 · v{}", env!("CARGO_PKG_VERSION")))
                .mono()
                .text_size(9.0)
                .line_height(14.0)
                .text_color(t.muted_foreground);
        });
    });
}

/// Compact heading shown instead of the side column on narrow windows.
fn compact_header(app: &App, ui: &mut Ui<'_>) {
    let t = app.theme;
    let lang = app.lang;
    ui.column().w_fill().gap(0.0).pb(4.0).children(|ui| {
        ui.text(format!("MIYU DESKTOP · v{}", env!("CARGO_PKG_VERSION")))
            .mono()
            .text_size(9.5)
            .letter_spacing(0.8)
            .text_color(t.muted_foreground);
        ui.column().w_fill().gap(6.0).pt(8.0).children(|ui| {
            ui.text(lang.t("Settings"))
                .text_size(38.0)
                .line_height(42.0)
                .font_bold()
                .text_color(t.foreground);
            ui.text(lang.t("Make Miyu feel like yours. Changes save automatically."))
                .text_size(12.5)
                .line_height(19.0)
                .text_color(t.muted_foreground)
                .w_fill();
        });
    });
}

// ---------------------------------------------------------------------------------------
// The five sections
// ---------------------------------------------------------------------------------------

/// Renders the scrolling panel. Returns each section wrapper's response (in order) so the
/// side index can scroll to it. Layout thresholds follow the measured panel width.
fn sections(
    app: &mut App,
    ui: &mut Ui<'_>,
    state: &mut SettingsViewState,
    now: Instant,
) -> Vec<Response> {
    let panel_w = ui.available_width();
    let inline = panel_w >= ROW_INLINE_BELOW;
    let stacked = !inline;
    let two_cols = panel_w >= BINDINGS_TWO_COLS_BELOW;
    vec![
        appearance_section(app, ui, now, stacked, inline),
        audio_section(app, ui, now, stacked, inline),
        controls_section(app, ui, state, now, two_cols, inline),
        library_section(app, ui, now, inline),
        about_section(app, ui, stacked, inline),
    ]
}

/// 01 — Appearance: theme, language, pixel-perfect scaling, full-window note, FF speed.
fn appearance_section(
    app: &mut App,
    ui: &mut Ui<'_>,
    now: Instant,
    stacked: bool,
    inline: bool,
) -> Response {
    let (_, response) = ui.container(Style::column().w_fill().pb(4.0)).children_with_response(|ui| {
        let t = app.theme;
        let lang = app.lang;
        section_rule(ui, t, true);
        ui.column().w_fill().pt(18.0).children(|ui| {
            section_header(
                ui,
                &t,
                IconName::Palette,
                lang.t("Appearance"),
                lang.t("Theme, pixels and fast-forward"),
                FOLIOS[0],
                inline,
            );
            setting_row(
                ui,
                &t,
                lang.t("Theme"),
                lang.t("Dark is tuned for low-light sessions; Light keeps things airy."),
                t.muted_foreground,
                stacked,
                false,
                |ui| {
                    let changed = ui
                        .segmented(&mut app.settings.theme)
                        .small()
                        .aria_label(lang.t("Theme"))
                        .children(|group| {
                            group.item(ThemeMode::Dark, lang.t("Dark")).icon(IconName::Moon);
                            group.item(ThemeMode::Light, lang.t("Light")).icon(IconName::Sun);
                        });
                    if changed {
                        app.apply_settings();
                        ui.set_theme(app.theme);
                        save_settings(app, now);
                        ui.request_repaint();
                    }
                },
            );
            setting_row(
                ui,
                &t,
                lang.t("Language"),
                lang.t("Interface language. Follow the Windows display language, or set it explicitly."),
                t.muted_foreground,
                stacked,
                false,
                |ui| {
                    let options: Vec<(Language, String)> = Language::ALL
                        .iter()
                        .map(|&language| {
                            let label = if language == Language::System {
                                format!("{} · {}", lang.t("System"), lang.native_name())
                            } else {
                                language.label(lang).to_string()
                            };
                            (language, label)
                        })
                        .collect();
                    let changed = ui
                        .select(&mut app.settings.language, &options)
                        .w(238)
                        .aria_label(lang.t("Language"))
                        .changed();
                    if changed {
                        app.apply_settings();
                        ui.set_theme(app.theme);
                        save_settings(app, now);
                        ui.request_repaint();
                    }
                },
            );
            setting_row(
                ui,
                &t,
                lang.t("Pixel-perfect scaling"),
                lang.t("Integer-scale the game canvas with nearest-neighbour pixels. Turn off to fill the stage."),
                t.muted_foreground,
                stacked,
                false,
                |ui| {
                    let changed = ui
                        .switch(&mut app.settings.integer_scale, "")
                        .aria_label(lang.t("Pixel-perfect scaling"))
                        .changed();
                    if changed {
                        // The player paint reads `settings.integer_scale` directly; applying
                        // also refreshes the shared state and schedules the next frame.
                        app.apply_settings();
                        save_settings(app, now);
                        ui.request_repaint();
                    }
                },
            );
            setting_row(
                ui,
                &t,
                lang.t("Full-window player"),
                "The CPUI player fills the window edge to edge with nearest-neighbour pixels. With Pixel-perfect scaling on, the frame is integer-scaled and centred on black bars. Hover the top strip or pause to reveal the floating HUD; F11 toggles fullscreen and Esc leaves the player.",
                t.muted_foreground,
                stacked,
                false,
                |ui| {
                    ui.badge(lang.t("Fixed for now"));
                },
            );
            setting_row(
                ui,
                &t,
                lang.t("Fast-forward speed"),
                lang.t("How fast fast-forward runs above normal speed, whether toggled in the player or held with Tab."),
                t.muted_foreground,
                stacked,
                true,
                |ui| {
                    let changed = ui
                        .segmented(&mut app.settings.fast_forward_speed)
                        .small()
                        .aria_label(lang.t("Fast-forward speed"))
                        .children(|group| {
                            for speed in MIN_FAST_FORWARD_SPEED..=MAX_FAST_FORWARD_SPEED {
                                group.item(speed, format!("{speed}×"));
                            }
                        });
                    if changed {
                        app.settings.fast_forward_speed = app
                            .settings
                            .fast_forward_speed
                            .clamp(MIN_FAST_FORWARD_SPEED, MAX_FAST_FORWARD_SPEED);
                        app.apply_settings();
                        save_settings(app, now);
                    }
                },
            );
        });
    });
    response
}

/// 02 — Audio: master switch + device status, mute, and volume (slider plus -/+ buttons).
fn audio_section(
    app: &mut App,
    ui: &mut Ui<'_>,
    now: Instant,
    stacked: bool,
    inline: bool,
) -> Response {
    let (_, response) =
        ui.container(Style::column().w_fill().pb(4.0))
            .children_with_response(|ui| {
                let t = app.theme;
                let lang = app.lang;
                section_rule(ui, t, false);
                ui.column().w_fill().pt(18.0).children(|ui| {
                    section_header(
                        ui,
                        &t,
                        IconName::Volume,
                        lang.t("Audio"),
                        lang.t("Playback and volume"),
                        FOLIOS[1],
                        inline,
                    );
                    let (status, status_color) = audio_status(app);
                    setting_row(
                        ui,
                        &t,
                        lang.t("Audio output"),
                        &status,
                        status_color,
                        stacked,
                        false,
                        |ui| {
                            let changed = ui
                                .switch(&mut app.settings.audio_enabled, "")
                                .aria_label(lang.t("Audio output"))
                                .changed();
                            if changed {
                                app.apply_settings();
                                save_settings(app, now);
                            }
                        },
                    );
                    setting_row(
                        ui,
                        &t,
                        lang.t("Mute"),
                        lang.t("Silence audio without changing the volume level."),
                        t.muted_foreground,
                        stacked,
                        false,
                        |ui| {
                            let changed = ui
                                .switch(&mut app.settings.muted, "")
                                .aria_label(lang.t("Mute"))
                                .changed();
                            if changed {
                                app.apply_settings();
                                save_settings(app, now);
                            }
                        },
                    );
                    setting_row(
                ui,
                &t,
                lang.t("Volume"),
                lang.t("Master volume for emulated sound. You can also use the − and + buttons."),
                t.muted_foreground,
                stacked,
                true,
                |ui| {
                    let mut percent = (app.settings.volume.clamp(0.0, 1.0) * 100.0).round();
                    let down = ui
                        .button("−")
                        .small()
                        .ghost()
                        .aria_label(format!("{} −", lang.t("Volume")))
                        .tooltip(format!("{} −", lang.t("Volume")))
                        .clicked();
                    let slide_changed = ui
                        .slider(&mut percent, 0.0..=100.0)
                        .step(5.0)
                        .w(190.0)
                        .aria_label(lang.t("Volume"))
                        .changed();
                    let up = ui
                        .button("+")
                        .small()
                        .ghost()
                        .aria_label(format!("{} +", lang.t("Volume")))
                        .tooltip(format!("{} +", lang.t("Volume")))
                        .clicked();
                    if down {
                        percent = (percent - 5.0).max(0.0);
                    }
                    if up {
                        percent = (percent + 5.0).min(100.0);
                    }
                    if down || up || slide_changed {
                        let volume = (percent.clamp(0.0, 100.0) / 100.0).clamp(0.0, 1.0);
                        app.settings.volume = volume;
                        app.apply_settings();
                        save_settings(app, now);
                    }
                    ui.text(format!("{percent:.0}%"))
                        .mono()
                        .text_sm()
                        .text_color(t.muted_foreground);
                },
            );
                });
            });
    response
}

/// 03 — Controls: the remappable game buttons, reset, and the fixed player shortcuts.
fn controls_section(
    app: &mut App,
    ui: &mut Ui<'_>,
    state: &mut SettingsViewState,
    now: Instant,
    two_cols: bool,
    inline: bool,
) -> Response {
    let (_, response) = ui.container(Style::column().w_fill().pb(4.0)).children_with_response(|ui| {
        let t = app.theme;
        let lang = app.lang;
        section_rule(ui, t, false);
        ui.column().w_fill().pt(18.0).children(|ui| {
            section_header(
                ui,
                &t,
                IconName::Keyboard,
                lang.t("Controls"),
                lang.t("Click a binding, then press a key · Esc cancels"),
                FOLIOS[2],
                inline,
            );
            if two_cols {
                ui.row().w_fill().gap(24.0).items_start().pt(6.0).children(|ui| {
                    for column in 0..2usize {
                        ui.column().w_fill().gap(0.0).children(|ui| {
                            for (index, button) in BINDING_ORDER.into_iter().enumerate() {
                                if index % 2 == column {
                                    let last = index + 2 >= BINDING_ORDER.len();
                                    binding_row(app, ui, state, button, last);
                                }
                            }
                        });
                    }
                });
            } else {
                ui.column().w_fill().gap(0.0).pt(6.0).children(|ui| {
                    for (index, button) in BINDING_ORDER.into_iter().enumerate() {
                        let last = index + 1 == BINDING_ORDER.len();
                        binding_row(app, ui, state, button, last);
                    }
                });
            }
            section_rule(ui, t, false);
            ui.row().w_fill().gap(20.0).items_center().py(12.0).children(|ui| {
                ui.text(lang.t("Bindings are stored in settings.json. Keys already in use are swapped automatically."))
                    .text_size(11.5)
                    .line_height(17.0)
                    .text_color(t.muted_foreground)
                    .w_fill();
                if ui
                    .button(lang.t("Reset to defaults"))
                    .icon(IconName::RotateCcw)
                    .outline()
                    .small()
                    .clicked()
                {
                    state.rebind = None;
                    app.settings.keymap.reset();
                    app.apply_settings();
                    if save_settings(app, now) {
                        let message = app.lang.t("Controls reset to defaults");
                        app.show_toast(message, ToastKind::Info, now);
                    }
                }
            });
            section_rule(ui, t, false);
            ui.column().w_fill().gap(12.0).pt(16.0).pb(14.0).children(|ui| {
                ui.row().w_fill().items_center().gap(8.0).children(|ui| {
                    ui.icon(IconName::Keyboard).size(14.0).text_color(t.muted_foreground);
                    ui.text(lang.t("App shortcuts"))
                        .text_size(12.5)
                        .font_semibold()
                        .text_color(t.foreground);
                    ui.text(lang.t("Fixed for now"))
                        .text_size(11.5)
                        .text_color(t.muted_foreground);
                    ui.spacer();
                });
                ui.flow().gap_x(22.0).gap_y(11.0).w_fill().children(|ui| {
                    for (key, label) in SHORTCUTS {
                        ui.row().items_center().gap(8.0).children(|ui| {
                            ui.kbd(key);
                            ui.text(lang.t(label))
                                .text_size(12.0)
                                .text_color(t.muted_foreground);
                        });
                    }
                });
            });
        });
    });
    response
}

/// One key binding row: the button label on the left, its key (or the waiting hint) on the
/// right. Clicking starts capture; clicking the waiting row again cancels it.
fn binding_row(
    app: &mut App,
    ui: &mut Ui<'_>,
    state: &mut SettingsViewState,
    button: GameButton,
    last: bool,
) {
    let t = app.theme;
    let lang = app.lang;
    let waiting = state.rebind == Some(button);
    let key_label = if waiting {
        lang.t("Press a key…").to_string()
    } else {
        pretty_key(app.settings.keymap.get(button))
    };
    ui.column().w_fill().children(|ui| {
        ui.row()
            .w_fill()
            .items_center()
            .justify_between()
            .gap(12.0)
            .h(42.0)
            .children(|ui| {
                ui.text(i18n::button_label(lang, button))
                    .text_size(12.5)
                    .font_medium()
                    .text_color(if waiting {
                        t.accent
                    } else {
                        t.muted_foreground
                    });
                let element = ui.button(key_label).small();
                let element = if waiting {
                    element.primary()
                } else {
                    element.outline()
                };
                if element.clicked() {
                    if waiting {
                        state.rebind = None;
                    } else {
                        state.rebind = Some(button);
                        state.capture_armed = !capture::any_down(key_down);
                        ui.request_repaint();
                    }
                }
            });
        if !last {
            ui.container(Style::default().w_fill().h(1.0).bg(t.border));
        }
    });
}

/// 04 — Library folders: scanned count, the folder list with remove buttons, add and rescan.
fn library_section(app: &mut App, ui: &mut Ui<'_>, now: Instant, inline: bool) -> Response {
    let (_, response) = ui
        .container(Style::column().w_fill().pb(4.0))
        .children_with_response(|ui| {
            let t = app.theme;
            let lang = app.lang;
            section_rule(ui, t, false);
            ui.column().w_fill().pt(18.0).children(|ui| {
                section_header(
                    ui,
                    &t,
                    IconName::FolderOpen,
                    lang.t("Library folders"),
                    lang.t("Scanned for .gb, .gbc and .gba files"),
                    FOLIOS[3],
                    inline,
                );
                let dirs = app.settings.library_dirs.clone();
                ui.column().w_fill().gap(0.0).pt(8.0).children(|ui| {
                    ui.text(i18n::library_summary(lang, app.library.len(), dirs.len()))
                        .text_size(12.0)
                        .text_color(t.muted_foreground);
                    if dirs.is_empty() {
                        ui.row()
                            .w_fill()
                            .items_center()
                            .gap(9.0)
                            .py(14.0)
                            .children(|ui| {
                                ui.icon(IconName::Folder)
                                    .size(15.0)
                                    .text_color(t.muted_foreground);
                                ui.text(lang.t("No folders yet. Add one to build your library."))
                                    .text_size(12.0)
                                    .line_height(18.0)
                                    .text_color(t.muted_foreground)
                                    .w_fill();
                            });
                    } else {
                        ui.column().w_fill().pt(4.0).children(|ui| {
                            for (index, dir) in dirs.iter().enumerate() {
                                ui.column().w_fill().children(|ui| {
                                    ui.row().w_fill().items_center().gap(10.0).h(44.0).children(
                                        |ui| {
                                            ui.icon(IconName::Folder)
                                                .size(15.0)
                                                .text_color(t.muted_foreground);
                                            ui.text(dir.display().to_string())
                                                .mono()
                                                .text_size(11.5)
                                                .text_color(t.muted_foreground)
                                                .truncate()
                                                .w_fill();
                                            let remove = lang.t("Remove folder");
                                            if ui
                                                .button(remove)
                                                .icon(IconName::Trash)
                                                .ghost()
                                                .small()
                                                .icon_only()
                                                .tooltip(remove)
                                                .aria_label(remove)
                                                .clicked()
                                            {
                                                remove_library_dir(app, dir, now);
                                            }
                                        },
                                    );
                                    if index + 1 < dirs.len() {
                                        ui.container(Style::default().w_fill().h(1.0).bg(t.border));
                                    }
                                });
                            }
                        });
                    }
                    section_rule(ui, t, false);
                    ui.flow()
                        .gap_x(10.0)
                        .gap_y(10.0)
                        .w_fill()
                        .items_center()
                        .pt(14.0)
                        .pb(14.0)
                        .children(|ui| {
                            if ui
                                .button(lang.t("Add folder"))
                                .icon(IconName::Plus)
                                .small()
                                .primary()
                                .clicked()
                            {
                                ui.show_file_dialog(
                                    ADD_FOLDER_DIALOG,
                                    FileDialog::open_folder().title(lang.t("Add folder")),
                                );
                            }
                            if ui
                                .button(lang.t("Rescan library"))
                                .icon(IconName::Refresh)
                                .outline()
                                .small()
                                .clicked()
                            {
                                rescan_library(app, now);
                            }
                        });
                });
            });
        });
    response
}

/// 05 — About: app version, emulation core and ABI, core library path, CPUI interface, fonts.
fn about_section(app: &mut App, ui: &mut Ui<'_>, stacked: bool, inline: bool) -> Response {
    let (_, response) = ui.container(Style::column().w_fill().pb(4.0)).children_with_response(|ui| {
        let t = app.theme;
        let lang = app.lang;
        section_rule(ui, t, false);
        ui.column().w_fill().pt(18.0).children(|ui| {
            section_header(ui, &t, IconName::Info, lang.t("About"), "", FOLIOS[4], inline);
            let (core_label, core_color) = match core_info() {
                Ok(info) => (
                    format!("Miyu {} · C ABI {}", info.version, info.abi),
                    t.muted_foreground,
                ),
                Err(err) => (
                    i18n::tf(lang, "Unavailable · {0}", &[err.as_str()]),
                    t.danger,
                ),
            };
            let dll_label = core_path()
                .as_ref()
                .map(|path| path.display().to_string())
                .unwrap_or_else(|| lang.t("miyu.dll not found").to_string());
            setting_row(
                ui,
                &t,
                lang.t("Miyu Desktop"),
                lang.t("A native, calm frontend for the Miyu emulator."),
                t.muted_foreground,
                stacked,
                false,
                |ui| {
                    ui.text(format!("v{}", env!("CARGO_PKG_VERSION")))
                        .mono()
                        .text_sm()
                        .text_color(t.muted_foreground)
                        .w(META_W)
                        .truncate()
                        .text_align(Align::End);
                },
            );
            setting_row(
                ui,
                &t,
                lang.t("Emulation core"),
                lang.t("Loaded at runtime through the versioned C ABI."),
                t.muted_foreground,
                stacked,
                false,
                |ui| {
                    ui.text(&core_label)
                        .mono()
                        .text_sm()
                        .text_color(core_color)
                        .w(META_W)
                        .truncate()
                        .text_align(Align::End);
                },
            );
            setting_row(
                ui,
                &t,
                lang.t("Core library"),
                lang.t("Override with the MIYU_DLL environment variable if needed."),
                t.muted_foreground,
                stacked,
                false,
                |ui| {
                    ui.text(&dll_label)
                        .mono()
                        .text_sm()
                        .text_color(t.muted_foreground)
                        .w(META_W)
                        .truncate()
                        .text_align(Align::End);
                },
            );
            setting_row(
                ui,
                &t,
                lang.t("Interface"),
                "CPU-rendered interface. Dark and light themes follow the setting above.",
                t.muted_foreground,
                stacked,
                false,
                |ui| {
                    ui.text("CPUI 0.4")
                        .mono()
                        .text_sm()
                        .text_color(t.muted_foreground)
                        .w(META_W)
                        .truncate()
                        .text_align(Align::End);
                },
            );
            ui.column().w_fill().gap(6.0).pt(14.0).pb(10.0).children(|ui| {
                ui.text(lang.t("Fonts"))
                    .text_size(13.5)
                    .font_semibold()
                    .text_color(t.foreground);
                let notice = format!(
                    "{} Instrument Serif © 2022 The Instrument Serif Project Authors (SIL OFL 1.1).",
                    lang.t("HarmonyOS Sans Fonts are used in this application (© Huawei Device Co., Ltd., HarmonyOS Sans Fonts License Agreement). Maple Mono © 2022 The Maple Mono Project Authors (SIL OFL 1.1).")
                );
                ui.text(notice)
                    .text_size(11.5)
                    .line_height(18.0)
                    .text_color(t.muted_foreground)
                    .w_fill();
                let embedded_note = if crate::fonts::embedded() {
                    "Bundled fonts are embedded in this build: HarmonyOS Sans SC · Maple Mono NF CN · Instrument Serif."
                } else {
                    "System font fallback: build with --features embedded-fonts to embed HarmonyOS Sans SC, Maple Mono NF CN and Instrument Serif."
                };
                ui.text(embedded_note)
                    .text_size(11.5)
                    .line_height(17.0)
                    .text_color(t.muted_foreground)
                    .w_fill();
            });
            ui.row().w_fill().items_center().gap(8.0).pt(16.0).pb(4.0).children(|ui| {
                ui.container(Style::default().w(16.0).h(1.0).bg(t.border_strong));
                ui.text(format!(
                    "MIYU DESKTOP · v{} · CPUI 0.4",
                    env!("CARGO_PKG_VERSION")
                ))
                .mono()
                .text_size(9.0)
                .letter_spacing(0.6)
                .text_color(t.muted_foreground);
            });
        });
    });
    response
}

// ---------------------------------------------------------------------------------------
// Shared row / section helpers
// ---------------------------------------------------------------------------------------

/// A section's top hairline: stronger for the first section so the column has a clear start.
fn section_rule(ui: &mut Ui<'_>, t: Theme, first: bool) {
    ui.container(Style::default().w_fill().h(1.0).bg(if first {
        t.border_strong
    } else {
        t.border
    }));
}

/// Section header: accent icon, 14 px title, quiet hint and a mono folio. On wide panels the
/// hint sits inline before the folio; on narrow panels it moves under the title row.
fn section_header(
    ui: &mut Ui<'_>,
    t: &Theme,
    icon: IconName,
    title: &str,
    hint: &str,
    folio: &str,
    inline: bool,
) {
    if inline {
        ui.row().w_fill().items_center().gap(9.0).children(|ui| {
            ui.icon(icon).size(16.0).text_color(t.accent);
            ui.text(title)
                .text_size(14.0)
                .font_semibold()
                .text_color(t.foreground);
            if hint.is_empty() {
                ui.spacer();
            } else {
                ui.text(hint)
                    .text_size(11.5)
                    .line_height(16.0)
                    .text_color(t.muted_foreground)
                    .w_fill();
            }
            ui.text(folio)
                .mono()
                .text_size(9.5)
                .text_color(t.muted_foreground);
        });
    } else {
        ui.column().w_fill().gap(3.0).children(|ui| {
            ui.row().w_fill().items_center().gap(9.0).children(|ui| {
                ui.icon(icon).size(16.0).text_color(t.accent);
                ui.text(title)
                    .text_size(14.0)
                    .font_semibold()
                    .text_color(t.foreground);
                ui.spacer();
                ui.text(folio)
                    .mono()
                    .text_size(9.5)
                    .text_color(t.muted_foreground);
            });
            if !hint.is_empty() {
                ui.text(hint)
                    .text_size(11.5)
                    .line_height(16.0)
                    .text_color(t.muted_foreground)
                    .w_fill();
            }
        });
    }
}

/// One setting row: title and supporting copy on the left, the control on the right, and a
/// hairline below everything but the last row. Narrow panels stack the control under the copy.
#[allow(clippy::too_many_arguments)]
fn setting_row(
    ui: &mut Ui<'_>,
    t: &Theme,
    title: &str,
    note: &str,
    note_color: Color,
    stacked: bool,
    last: bool,
    control: impl FnOnce(&mut Ui<'_>),
) {
    ui.column().w_fill().children(|ui| {
        if stacked {
            ui.column().w_fill().gap(10.0).py(14.0).children(|ui| {
                row_text(ui, t, title, note, note_color);
                ui.row()
                    .w_fill()
                    .gap(8.0)
                    .items_center()
                    .children(|ui| control(ui));
            });
        } else {
            ui.row()
                .w_fill()
                .gap(24.0)
                .items_center()
                .py(14.0)
                .children(|ui| {
                    row_text(ui, t, title, note, note_color);
                    ui.row().gap(8.0).items_center().children(|ui| control(ui));
                });
        }
        if !last {
            ui.container(Style::default().w_fill().h(1.0).bg(t.border));
        }
    });
}

/// Left half of a setting row: semibold title above the supporting copy.
fn row_text(ui: &mut Ui<'_>, t: &Theme, title: &str, note: &str, note_color: Color) {
    ui.column().w_fill().min_w(0.0).gap(4.0).children(|ui| {
        ui.text(title)
            .text_size(13.5)
            .font_semibold()
            .text_color(t.foreground);
        ui.text(note)
            .text_size(12.0)
            .line_height(18.0)
            .text_color(note_color)
            .w_fill();
    });
}

/// Bottom-left transient message, the same placement as the player HUD. App::ui clears the
/// toast at expiry; schedule one frame after it so the message disappears without input.
fn toast_overlay(app: &App, ui: &mut Ui<'_>) {
    let Some(toast) = &app.toast else {
        return;
    };
    let accent = match toast.kind {
        ToastKind::Error => app.theme.danger,
        ToastKind::Success => app.theme.success,
        ToastKind::Info => app.theme.accent,
    };
    let message = toast.message.clone();
    let remaining = toast.until.saturating_duration_since(Instant::now());
    ui.request_repaint_after(remaining + Duration::from_millis(40));
    let (_, height) = ui.window_size();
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

// ---------------------------------------------------------------------------------------
// Settings actions
// ---------------------------------------------------------------------------------------

/// Persists settings; on failure shows the "Save failed" toast and returns false.
fn save_settings(app: &mut App, now: Instant) -> bool {
    match app.settings.save() {
        Ok(()) => true,
        Err(err) => {
            let err = err.to_string();
            let message = i18n::tf(app.lang, "Save failed: {0}", &[err.as_str()]);
            app.show_toast(message, ToastKind::Error, now);
            false
        }
    }
}

/// Polls the native folder picker opened by "Add folder". CPUI delivers the result in the
/// frame the dialog closes; Chosen adds and rescans, Unavailable explains the failure.
fn handle_folder_dialog(app: &mut App, ui: &mut Ui<'_>, now: Instant) {
    match ui.file_dialog_outcome(ADD_FOLDER_DIALOG) {
        Some(FileDialogOutcome::Chosen(paths)) => {
            if let Some(dir) = paths.first().cloned() {
                add_library_folder(app, &dir, now);
            }
        }
        Some(FileDialogOutcome::Unavailable) => {
            app.show_toast(
                "The system folder dialog is unavailable",
                ToastKind::Error,
                now,
            );
        }
        Some(FileDialogOutcome::Cancelled) | None => {}
        Some(_) => {}
    }
}

/// Adds one library folder (once), remembers it as the last directory, saves and rescans.
fn add_library_folder(app: &mut App, dir: &Path, now: Instant) -> bool {
    if app
        .settings
        .library_dirs
        .iter()
        .any(|existing| existing == dir)
    {
        let count = app.rescan_library();
        let message = i18n::library_refreshed(app.lang, count);
        app.show_toast(message, ToastKind::Info, now);
        return false;
    }
    app.settings.library_dirs.push(dir.to_path_buf());
    app.settings.last_dir = Some(dir.to_path_buf());
    let saved = save_settings(app, now);
    let count = app.rescan_library();
    if saved {
        let message = i18n::library_folder_added(app.lang, count);
        app.show_toast(message, ToastKind::Success, now);
    }
    true
}

/// Removes one library folder, saves and rescans. Returns whether the folder was present.
fn remove_library_dir(app: &mut App, dir: &Path, now: Instant) -> bool {
    let before = app.settings.library_dirs.len();
    app.settings.library_dirs.retain(|existing| existing != dir);
    if app.settings.library_dirs.len() == before {
        return false;
    }
    let saved = save_settings(app, now);
    app.rescan_library();
    if saved {
        let message = app.lang.t("Folder removed from library");
        app.show_toast(message, ToastKind::Info, now);
    }
    true
}

/// "Rescan library": drops stale recents, saves, scans the folders and reports the count.
fn rescan_library(app: &mut App, now: Instant) {
    app.settings.prune_recent();
    let saved = save_settings(app, now);
    let count = app.rescan_library();
    if saved {
        let message = i18n::library_refreshed(app.lang, count);
        app.show_toast(message, ToastKind::Info, now);
    }
}

/// The audio status line under "Audio output", following the worker device report (the
/// same strings the desktop settings view uses). No session yet: the device opens with a ROM.
fn audio_status(app: &App) -> (String, Color) {
    let t = app.theme;
    let lang = app.lang;
    let rate = crate::audio::DEFAULT_SAMPLE_RATE;
    if !app.audio_enabled {
        return (lang.t("Audio unavailable").to_string(), t.muted_foreground);
    }
    if !app.settings.audio_enabled || app.settings.muted {
        return (lang.t("Muted").to_string(), t.muted_foreground);
    }
    if app.worker.is_some() {
        let ok = app.shared.audio_ok();
        let error = app.shared.audio_error();
        if ok {
            let rate = rate.to_string();
            let text = i18n::tf(
                lang,
                "Output device is ready at {0} Hz stereo.",
                &[rate.as_str()],
            );
            return (text, t.success);
        }
        if let Some(err) = error {
            let text = i18n::tf(
                lang,
                "Audio device unavailable ({0}). The game still runs silently.",
                &[err.as_str()],
            );
            return (text, t.danger);
        }
        // The worker reports the device right after it opens it on its first tick.
        if app.shared.frames() == 0 {
            return (format!("{rate} Hz stereo"), t.muted_foreground);
        }
        return (
            lang.t("No audio device found. The game still runs silently.")
                .to_string(),
            t.warning,
        );
    }
    (format!("{rate} Hz stereo"), t.muted_foreground)
}

/// Process-wide immutable core metadata, loaded once when About is first shown.
fn core_info() -> &'static Result<crate::runtime::CoreInfo, String> {
    static CORE: OnceLock<Result<crate::runtime::CoreInfo, String>> = OnceLock::new();
    CORE.get_or_init(crate::runtime::core_info)
}

/// Path of the loaded `miyu.dll` (or `None`), cached with [`core_info`].
fn core_path() -> &'static Option<PathBuf> {
    static PATH: OnceLock<Option<PathBuf>> = OnceLock::new();
    PATH.get_or_init(crate::runtime::dll_path)
}

// ---------------------------------------------------------------------------------------
// Key-binding capture
// ---------------------------------------------------------------------------------------

/// Reads one Win32 virtual key through the player's shared async-key-state helper.
fn key_down(vk: i32) -> bool {
    input::is_key_down(vk)
}

/// Rebinds `button` to `key`, swapping the old binding with any other button already using
/// `key` (case-insensitively, as `KeyMap::mask_for` matches). Returns the swapped button.
fn apply_binding(map: &mut KeyMap, button: GameButton, key: &str) -> Option<GameButton> {
    let old = map.get(button).to_string();
    let mut swapped = None;
    for other in GameButton::ALL {
        if other != button && same_key(map.get(other), key) {
            map.set(other, old.clone());
            swapped = Some(other);
        }
    }
    map.set(button, key.to_string());
    swapped
}

/// Whether two stored key names are the same key, ignoring case and surrounding space.
fn same_key(a: &str, b: &str) -> bool {
    a.trim().eq_ignore_ascii_case(b.trim())
}

/// Polls the capture while a binding waits for a key. `capture_armed` is set as soon as no
/// bindable key is held, so the click/Enter/Space that started capture cannot bind itself.
fn poll_rebind(app: &mut App, ui: &mut Ui<'_>, state: &mut SettingsViewState, now: Instant) {
    let Some(button) = state.rebind else {
        return;
    };
    // Keep CPUI drawing so the Win32 key state is sampled at the display refresh rate.
    ui.request_repaint();
    if !state.capture_armed {
        if capture::any_down(key_down) {
            return;
        }
        state.capture_armed = true;
    }
    match capture::pressed(key_down) {
        None => {}
        Some(capture::Captured::Cancel) => {
            state.rebind = None;
        }
        Some(capture::Captured::Key(key)) => {
            state.rebind = None;
            apply_binding(&mut app.settings.keymap, button, key);
            app.apply_settings();
            if save_settings(app, now) {
                let label = i18n::button_label(app.lang, button);
                let pretty = pretty_key(key);
                let message = i18n::tf(
                    app.lang,
                    "{0} is now bound to {1}",
                    &[label, pretty.as_str()],
                );
                app.show_toast(message, ToastKind::Info, now);
            }
        }
    }
}

/// Reverse mapping from Win32 virtual-key codes to the canonical key names stored in
/// `settings.keymap` (the names `crate::input::vk_for_key` resolves back to the same keys).
mod capture {
    use std::sync::OnceLock;

    /// What one Win32 key poll found: nothing, Escape (cancel), or a bindable key name.
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub(super) enum Captured {
        Cancel,
        Key(&'static str),
    }

    /// Keyboard keys that can be captured, in scan order: Escape first (it cancels), then
    /// named keys, punctuation, letters, digits and numpad digits. Modifier keys (Shift,
    /// Ctrl, Alt, Win, Caps Lock) are deliberately absent: they are ignored while capturing,
    /// matching the GPUI player where a modified key binds the key itself (Shift+X -> x).
    pub(super) fn candidates() -> &'static [(i32, &'static str)] {
        static CANDIDATES: OnceLock<Vec<(i32, &'static str)>> = OnceLock::new();
        CANDIDATES.get_or_init(|| {
            let mut keys: Vec<(i32, &'static str)> = vec![(0x1B, "escape")];
            const NAMED: &[(i32, &str)] = &[
                (0x08, "backspace"),
                (0x09, "tab"),
                (0x0D, "enter"),
                (0x20, "space"),
                (0x21, "pageup"),
                (0x22, "pagedown"),
                (0x23, "end"),
                (0x24, "home"),
                (0x25, "left"),
                (0x26, "up"),
                (0x27, "right"),
                (0x28, "down"),
                (0x2D, "insert"),
                (0x2E, "delete"),
                (0x70, "f1"),
                (0x71, "f2"),
                (0x72, "f3"),
                (0x73, "f4"),
                (0x74, "f5"),
                (0x75, "f6"),
                (0x76, "f7"),
                (0x77, "f8"),
                (0x78, "f9"),
                (0x79, "f10"),
                (0x7A, "f11"),
                (0x7B, "f12"),
                (0xBA, ";"),
                (0xBB, "="),
                (0xBC, ","),
                (0xBD, "-"),
                (0xBE, "."),
                (0xBF, "/"),
                (0xC0, "`"),
                (0xDB, "["),
                (0xDC, "\\"),
                (0xDD, "]"),
                (0xDE, "'"),
            ];
            keys.extend_from_slice(NAMED);
            const LETTERS: [&str; 26] = [
                "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p",
                "q", "r", "s", "t", "u", "v", "w", "x", "y", "z",
            ];
            for (index, name) in LETTERS.iter().enumerate() {
                keys.push((0x41 + index as i32, name));
            }
            const DIGITS: [&str; 10] = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"];
            for (index, name) in DIGITS.iter().enumerate() {
                keys.push((0x30 + index as i32, name));
            }
            const NUMPAD: [&str; 10] = [
                "numpad0", "numpad1", "numpad2", "numpad3", "numpad4", "numpad5", "numpad6",
                "numpad7", "numpad8", "numpad9",
            ];
            for (index, name) in NUMPAD.iter().enumerate() {
                keys.push((0x60 + index as i32, name));
            }
            keys
        })
    }

    /// Whether any bindable key (Escape included) is currently held.
    pub(super) fn any_down(down: impl Fn(i32) -> bool) -> bool {
        candidates().iter().any(|&(vk, _)| down(vk))
    }

    /// The first bindable key that is held, or `None`. Escape is reported as `Cancel`.
    pub(super) fn pressed(down: impl Fn(i32) -> bool) -> Option<Captured> {
        candidates().iter().find_map(|&(vk, name)| {
            if !down(vk) {
                return None;
            }
            Some(if vk == 0x1B {
                Captured::Cancel
            } else {
                Captured::Key(name)
            })
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::settings::Settings;

    #[test]
    fn every_capture_candidate_resolves_back_to_the_same_virtual_key() {
        for &(vk, name) in capture::candidates() {
            assert_eq!(
                input::vk_for_key(name),
                Some(vk),
                "candidate {name} must resolve to vk {vk:#x}"
            );
        }
    }

    #[test]
    fn capture_finds_letters_arrows_function_and_punctuation_keys() {
        assert_eq!(
            capture::pressed(|vk| vk == 0x58),
            Some(capture::Captured::Key("x"))
        );
        assert_eq!(
            capture::pressed(|vk| vk == 0x26),
            Some(capture::Captured::Key("up"))
        );
        assert_eq!(
            capture::pressed(|vk| vk == 0x7A),
            Some(capture::Captured::Key("f11"))
        );
        assert_eq!(
            capture::pressed(|vk| vk == 0xBD),
            Some(capture::Captured::Key("-"))
        );
        assert_eq!(
            capture::pressed(|vk| vk == 0x30),
            Some(capture::Captured::Key("0"))
        );
        assert_eq!(
            capture::pressed(|vk| vk == 0x67),
            Some(capture::Captured::Key("numpad7"))
        );
    }

    #[test]
    fn escape_cancels_instead_of_binding() {
        assert_eq!(
            capture::pressed(|vk| vk == 0x1B),
            Some(capture::Captured::Cancel)
        );
        assert_eq!(capture::pressed(|_| false), None);
        assert!(!capture::any_down(|_| false));
    }

    #[test]
    fn modifiers_and_unbindable_keys_are_not_captured() {
        // Shift, Ctrl, Alt, Caps Lock and the left Windows key are ignored.
        let down = |vk: i32| matches!(vk, 0x10 | 0x11 | 0x12 | 0x14 | 0x5B);
        assert_eq!(capture::pressed(down), None);
        assert!(!capture::any_down(down));
        // ...but the letter pressed with Shift is captured as the plain letter.
        let shifted_x = |vk: i32| vk == 0x10 || vk == 0x58;
        assert_eq!(
            capture::pressed(shifted_x),
            Some(capture::Captured::Key("x"))
        );
    }

    #[test]
    fn rebinding_swaps_the_button_that_held_the_key() {
        let mut map = KeyMap::default();
        // Defaults: A=x, B=z, R=s, L=a.
        assert_eq!(
            apply_binding(&mut map, GameButton::A, "z"),
            Some(GameButton::B)
        );
        assert_eq!(map.get(GameButton::A), "z");
        assert_eq!(map.get(GameButton::B), "x");
        // Pressing the key already bound to the chosen button changes nothing else.
        assert_eq!(apply_binding(&mut map, GameButton::B, "x"), None);
        assert_eq!(map.get(GameButton::B), "x");
        assert_eq!(map.get(GameButton::A), "z");
        // Collision matching is case-insensitive, like KeyMap::mask_for: R -> "z" swaps A.
        assert_eq!(
            apply_binding(&mut map, GameButton::R, "z"),
            Some(GameButton::A)
        );
        assert_eq!(map.get(GameButton::R), "z");
        assert_eq!(map.get(GameButton::A), "s");
        // A key nobody uses is simply bound.
        assert_eq!(apply_binding(&mut map, GameButton::Start, "numpad0"), None);
        assert_eq!(map.get(GameButton::Start), "numpad0");
    }

    #[test]
    fn key_names_match_ignoring_case_and_surrounding_space() {
        assert!(same_key("X", "x"));
        assert!(same_key(" enter ", "Enter"));
        assert!(!same_key("x", "z"));
        assert!(!same_key("", "x"));
    }

    #[test]
    fn rebinding_keeps_every_button_bound_to_a_distinct_default_key() {
        // Round-trip a few swaps: the KeyMap still resolves every default key to a button.
        let mut map = KeyMap::default();
        apply_binding(&mut map, GameButton::A, "enter");
        assert_eq!(map.get(GameButton::Start), "x");
        assert_eq!(map.get(GameButton::A), "enter");
        for button in GameButton::ALL {
            let key = map.get(button);
            assert!(!key.is_empty());
            assert!(
                map.mask_for(key)
                    .is_some_and(|mask| mask & button.mask() != 0)
            );
        }
    }

    /// An English, file-free App on the Settings page (never saves, so the user's real
    /// settings.json is untouched by these rendering tests).
    fn offscreen_app(theme: ThemeMode) -> App {
        let mut settings = Settings::default();
        settings.language = Language::English;
        settings.theme = theme;
        let mut app = App::with_shared(
            settings,
            crate::app::AppOptions::default(),
            std::sync::Arc::new(crate::player::Shared::new()),
        );
        app.set_page(Page::Settings);
        app
    }

    /// Renders the Settings page twice offscreen and returns the snapshot pixels (ARGB).
    fn render(theme: ThemeMode, width: f32, height: f32) -> Vec<u32> {
        let fonts = crate::fonts::font_set().0;
        let mut app = offscreen_app(theme);
        let mut target = cpui::Offscreen::with_fonts(width, height, 1.0, &fonts).unwrap();
        let mut ctx = cpui::Context::new(app.theme);
        let _ = ctx.frame(&mut target, &mut app);
        let out = ctx.frame(&mut target, &mut app);
        assert!(
            out.drawn,
            "the Settings page should paint at {width}x{height}"
        );
        assert_eq!(app.page, Page::Settings);
        target.snapshot().pixels.clone()
    }

    #[test]
    fn settings_page_renders_wide_compact_and_minimum_in_both_themes() {
        for (width, height) in [(1280.0_f32, 720.0_f32), (900.0, 600.0), (480.0, 320.0)] {
            let dark = render(ThemeMode::Dark, width, height);
            let light = render(ThemeMode::Light, width, height);
            assert_eq!(dark.len(), width as usize * height as usize);
            assert_ne!(
                dark, light,
                "Dark and Light must paint differently at {width}x{height}"
            );
            // The top-left pixel is the page canvas behind the transparent top bar.
            let dark_canvas = dark[0] & 0x00ff_ffff;
            let light_canvas = light[0] & 0x00ff_ffff;
            assert!(
                light_canvas > dark_canvas,
                "the light canvas must be brighter at {width}x{height}: {light_canvas:#x} vs {dark_canvas:#x}"
            );
            assert!(
                dark.windows(4).any(|pair| pair[0] != pair[1]),
                "the page must contain text and controls, not one flat colour"
            );
        }
    }

    #[test]
    fn settings_page_renders_folder_rows_and_a_toast_without_panicking() {
        let fonts = crate::fonts::font_set().0;
        let mut app = offscreen_app(ThemeMode::Light);
        app.settings.library_dirs = vec![
            PathBuf::from("C:/Users/example/ROMs/Game Boy Advance"),
            PathBuf::from("C:/Users/example/ROMs/Game Boy"),
        ];
        app.show_toast(
            "Folder removed from library",
            ToastKind::Info,
            Instant::now(),
        );
        let mut target = cpui::Offscreen::with_fonts(1280.0, 720.0, 1.0, &fonts).unwrap();
        let mut ctx = cpui::Context::new(app.theme);
        let _ = ctx.frame(&mut target, &mut app);
        let out = ctx.frame(&mut target, &mut app);
        assert!(out.drawn);
        assert!(
            app.toast.is_some(),
            "the toast must stay on screen until it expires"
        );
        // Narrow layout with folders too (rows stack under their copy).
        let mut narrow = cpui::Offscreen::with_fonts(480.0, 320.0, 1.0, &fonts).unwrap();
        let mut ctx = cpui::Context::new(app.theme);
        let out = ctx.frame(&mut narrow, &mut app);
        assert!(out.drawn);
    }
}
