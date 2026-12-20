// SPDX-License-Identifier: MPL-2.0
//! Library page for the CPUI frontend: the Pocket Library shelf.
//!
//! Scanned ROM folders become a quiet shelf of typographic cartridge plates. Every cover is
//! painted from CPUI primitives (rectangles, circles, lines and type) with a palette and a
//! composition derived deterministically from the game's title and path, so the shelf looks
//! the same on every launch without any placeholder art.
//!
//! Controls:
//! - Rescan re-reads every configured folder (app.settings.library_dirs) via App::rescan_library.
//! - Add folder opens the native CPUI folder dialog (FileDialog::open_folder), remembers the
//!   folder in settings.library_dirs, saves settings and rescans.
//! - Open ROM asks App::open_rom_dialog for the native file dialog; App::ui validates the pick
//!   and opens the player.
//! - Clicking a card, a row or its Play button calls App::open_rom_ui: validate, open the
//!   player, touch settings.recent, persist settings, switch to Page::Play and toast.
//! - Search filters locally by title, filename, platform and game code; the grid/list toggle
//!   switches between the cover shelf and a compact list.
//!
//! The view owns no domain state: library, recent, settings, theme and language live on App.
//! Only transient UI preferences (the search query and the grid/list mode) are kept in CPUI
//! frame-local state, so they survive frames while the page is open and reset when it closes.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::Instant;

use cpui::{
    Color, CursorIcon, FileDialog, FileDialogOutcome, Font, FontKind, FontWeight, IconName,
    Painter, Place, Rect, Style, Theme, Ui,
};

use crate::app::{App, Page, ToastKind, now_unix};
use crate::i18n;
use crate::library::{GameInfo, display_filename, format_size, state_key};

/// File-dialog key for Add folder (the Open ROM dialog key lives in app.rs and is handled by
/// App::ui for every page).
const FOLDER_DIALOG_KEY: &str = "miyu-add-library-folder";

/// Frame-local keys for the search query and the grid/list mode.
const QUERY_KEY: &str = "library-query";
const VIEW_KEY: &str = "library-view";

/// The editorial display face. fonts::font_set registers Instrument Serif as the first custom
/// stack (FontKind::Custom(0)); without that stack CPUI falls back to its UI font, so a missing
/// display face never breaks the page. App does not expose FontKinds yet, hence this constant.
const SERIF: FontKind = FontKind::Custom(0);

/// Portrait ratio of a cover plate (width x 1.25 = height).
const COVER_RATIO: f32 = 1.25;
/// Corner radius of a cover plate inside its card.
const COVER_RADIUS: f32 = 11.0;
/// Padding between a grid card's edge and its cover / text.
const CARD_PAD: f32 = 8.0;
/// Height of everything on a grid card except the cover: padding, title row, meta row and
/// filename row. Kept in one place so the virtual list's fixed row height always matches.
const CARD_CHROME_H: f32 = 95.0;
/// Extra space between grid rows.
const GRID_GAP_Y: f32 = 18.0;
/// Fixed row height of the list view (76 = 64 px card + breathing room).
const LIST_ROW_H: f32 = 76.0;

/// Grid or list presentation of the shelf.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum ViewMode {
    #[default]
    Grid,
    List,
}

/// One-shot UI action collected while building the frame and applied afterwards, once the
/// immutable borrows of App used by the widgets have ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Action {
    Home,
    Settings,
    PlayPage,
    Rescan,
    AddFolder,
    OpenRom,
    ToggleTheme,
    PlayGame(usize),
}

/// Sizes for the current window: how many cover columns fit, how wide a card and its cover are,
/// and whether the chrome should collapse for narrow or short windows.
#[derive(Clone, Copy, Debug, PartialEq)]
struct ShelfLayout {
    win_w: f32,
    win_h: f32,
    /// Window is too narrow for the full top bar and toolbar copy.
    narrow: bool,
    /// Window is too short or too narrow for the kicker, summary, search count and footer.
    compact: bool,
    pad: f32,
    gap: f32,
    cols: usize,
    card_w: f32,
    cover_w: f32,
    cover_h: f32,
    card_h: f32,
    row_h: f32,
}

impl ShelfLayout {
    fn for_window(win_w: f32, win_h: f32) -> ShelfLayout {
        let narrow = win_w < 760.0;
        let compact = win_h < 560.0 || win_w < 560.0;
        let pad = if win_w >= 1100.0 {
            40.0
        } else if win_w >= 700.0 {
            28.0
        } else {
            20.0
        };
        let content_w = (win_w - 2.0 * pad).max(240.0);
        let gap = if narrow { 14.0 } else { 18.0 };
        let min_card = if win_w >= 1600.0 { 210.0 } else { 176.0 };
        let cols = (((content_w + gap) / (min_card + gap)).floor() as usize).clamp(2, 7);
        let card_w = ((content_w - gap * (cols as f32 - 1.0)) / cols as f32).max(120.0);
        let cover_w = (card_w - 2.0 * CARD_PAD).max(60.0);
        let cover_h = (cover_w * COVER_RATIO).round();
        let card_h = cover_h + CARD_CHROME_H;
        ShelfLayout {
            win_w,
            win_h,
            narrow,
            compact,
            pad,
            gap,
            cols,
            card_w,
            cover_w,
            cover_h,
            card_h,
            row_h: card_h + GRID_GAP_Y,
        }
    }
}

/// Entry point called by App::ui for Page::Library.
pub fn ui(app: &mut App, ui: &mut Ui<'_>) {
    let now = Instant::now();
    // Keep CPUI's built-in widgets in step with app.theme. The runner seeds Options::theme at
    // startup; re-applying here means a theme change made by this view or Settings is picked
    // up on the very next Library frame. (set_theme is a no-op when the theme is unchanged.)
    ui.set_theme(app.theme);

    // Native Add-folder dialog result (the Open ROM dialog is polled by App::ui itself).
    take_folder_dialog_result(app, ui);

    // Transient view state: search query and grid/list mode.
    let mut query = ui.local(QUERY_KEY, String::new);
    let mut view = ui.local(VIEW_KEY, ViewMode::default);
    if app.library.is_empty() && !query.trim().is_empty() {
        query.clear();
    }

    let theme = app.theme;
    let (win_w, win_h) = ui.window_size();
    let layout = ShelfLayout::for_window(win_w, win_h);
    let shown = filter_games(&app.library, &query);
    let has_games = !app.library.is_empty();
    let search_active = !query.trim().is_empty();

    let mut action: Option<Action> = None;
    let app_ref: &App = app;
    ui.column().fill().bg(theme.background).children(|ui| {
        top_bar(ui, app_ref, &layout, &mut action);
        masthead(
            ui,
            app_ref,
            &layout,
            &mut query,
            &mut view,
            shown.len(),
            &mut action,
        );
        if !has_games {
            empty_library(ui, app_ref, &layout, &mut action);
        } else if search_active && shown.is_empty() {
            empty_search(ui, app_ref, &layout, &mut query);
        } else {
            shelf(ui, app_ref, &layout, &shown, &view, &query, &mut action);
        }
        if !layout.compact {
            footer(ui, app_ref, &layout);
        }
    });

    // Persist the frame-local preferences for the next frame.
    ui.local_mut(QUERY_KEY, String::new, |saved| *saved = query);
    ui.local_mut(VIEW_KEY, ViewMode::default, |saved| *saved = view);

    apply_action(app, ui, action, now);
    render_toast(app, ui);
}

// ---------------------------------------------------------------------------
// Actions and native dialogs
// ---------------------------------------------------------------------------

fn take_folder_dialog_result(app: &mut App, ui: &Ui<'_>) {
    enum Pick {
        Folder(PathBuf),
        Unavailable,
    }
    let pick = match ui.file_dialog_outcome(FOLDER_DIALOG_KEY) {
        Some(FileDialogOutcome::Chosen(paths)) => paths.first().cloned().map(Pick::Folder),
        Some(FileDialogOutcome::Unavailable) => Some(Pick::Unavailable),
        // Cancelled, still open, or a future outcome: nothing to do.
        _ => None,
    };
    match pick {
        Some(Pick::Folder(dir)) => add_library_folder(app, dir),
        Some(Pick::Unavailable) => app.show_toast(
            app.lang.t("The system file dialog is unavailable"),
            ToastKind::Error,
            Instant::now(),
        ),
        None => {}
    }
}

fn apply_action(app: &mut App, ui: &mut Ui<'_>, action: Option<Action>, now: Instant) {
    let Some(action) = action else {
        return;
    };
    match action {
        Action::Home => app.set_page(Page::Home),
        Action::Settings => app.set_page(Page::Settings),
        Action::PlayPage => app.set_page(Page::Play),
        Action::Rescan => rescan_library(app, now),
        Action::AddFolder => open_add_folder_dialog(app, ui),
        Action::OpenRom => app.open_rom_dialog(ui),
        Action::ToggleTheme => {
            app.settings.theme = app.settings.theme.toggled();
            app.refresh_theme();
            ui.set_theme(app.theme);
            if let Err(err) = app.settings.save() {
                let message = i18n::tf(app.lang, "Save failed: {0}", &[&err.to_string()]);
                app.show_toast(message, ToastKind::Error, now);
            }
        }
        Action::PlayGame(index) => {
            // open_rom_ui validates the ROM, opens the player, updates settings.recent, saves,
            // switches to Page::Play and reports success or failure through a toast.
            if let Some(path) = app.library.get(index).map(|game| game.path.clone()) {
                app.open_rom_ui(&path, now);
            }
        }
    }
}

/// Native folder picker. CPUI shows it after this frame and reports the pick to
/// take_folder_dialog_result on a later frame.
fn open_add_folder_dialog(app: &App, ui: &mut Ui<'_>) {
    let mut dialog = FileDialog::open_folder().title(app.lang.t("Add folder"));
    let start = app
        .settings
        .last_dir
        .clone()
        .filter(|dir| dir.is_dir())
        .or_else(|| {
            app.settings
                .library_dirs
                .iter()
                .find(|dir| dir.is_dir())
                .cloned()
        });
    if let Some(dir) = start {
        dialog = dialog.directory(dir);
    }
    ui.show_file_dialog(FOLDER_DIALOG_KEY, dialog);
}

/// Remembers dir in settings.library_dirs (deduplicated by canonical path key), saves settings,
/// rescans and toasts the number of games now in the library.
fn add_library_folder(app: &mut App, dir: PathBuf) {
    let now = Instant::now();
    let lang = app.lang;
    if !dir.is_dir() {
        let text = dir.display().to_string();
        let message = i18n::tf(lang, "Not a folder: {0}", &[&text]);
        app.show_toast(message, ToastKind::Error, now);
        return;
    }
    let key = state_key(&dir);
    let already = app
        .settings
        .library_dirs
        .iter()
        .any(|existing| state_key(existing) == key);
    if !already {
        app.settings.library_dirs.push(dir.clone());
    }
    app.settings.last_dir = Some(dir);
    let count = app.rescan_library();
    let message = i18n::library_folder_added(lang, count);
    match app.settings.save() {
        Ok(()) => app.show_toast(message, ToastKind::Success, now),
        Err(err) => {
            let message = i18n::tf(lang, "Save failed: {0}", &[&err.to_string()]);
            app.show_toast(message, ToastKind::Error, now);
        }
    }
}

/// Prunes recent entries whose ROMs disappeared, saves settings, rescans and toasts the result.
fn rescan_library(app: &mut App, now: Instant) {
    app.settings.prune_recent();
    let _ = app.settings.save();
    let count = app.rescan_library();
    let message = i18n::library_refreshed(app.lang, count);
    app.show_toast(message, ToastKind::Info, now);
}

// ---------------------------------------------------------------------------
// Top bar and masthead
// ---------------------------------------------------------------------------

fn top_bar(ui: &mut Ui<'_>, app: &App, layout: &ShelfLayout, action: &mut Option<Action>) {
    let t = app.theme;
    let lang = app.lang;
    let height = if layout.compact { 46.0 } else { 54.0 };
    ui.column().w_fill().children(|ui| {
        ui.row()
            .w_fill()
            .h(height)
            .px(layout.pad)
            .gap(12.0)
            .items_center()
            .justify_between()
            .children(|ui| {
                // Brand mark: two stacked chips (accent over ink) and the wordmark.
                ui.row().gap(9.0).items_center().children(|ui| {
                    ui.column().gap(2.0).children(|ui| {
                        ui.container(Style::default().w(8.0).h(8.0).rounded(2.0).bg(t.accent));
                        ui.container(Style::default().w(8.0).h(8.0).rounded(2.0).bg(t.foreground));
                    });
                    ui.text("Miyu")
                        .font(SERIF)
                        .text_size(25.0)
                        .text_color(t.foreground);
                    if !layout.narrow {
                        ui.text("POCKET LIBRARY")
                            .mono()
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_size(9.5)
                            .letter_spacing(1.5)
                            .text_color(t.muted_foreground);
                    }
                });

                ui.row().gap(8.0).items_center().children(|ui| {
                    // Page navigation: the same three destinations as the Home and Settings
                    // pages, with Library selected here.
                    let mut current = Page::Library;
                    let changed = ui
                        .segmented(&mut current)
                        .small()
                        .aria_label("Navigation")
                        .children(|group| {
                            if layout.narrow {
                                group
                                    .item(Page::Home, lang.t("Home"))
                                    .icon(IconName::Home)
                                    .icon_only()
                                    .tooltip(lang.t("Home"));
                                group
                                    .item(Page::Library, lang.t("Library"))
                                    .icon(IconName::Bookmark)
                                    .icon_only()
                                    .tooltip(lang.t("Library"));
                                group
                                    .item(Page::Settings, lang.t("Settings"))
                                    .icon(IconName::Settings)
                                    .icon_only()
                                    .tooltip(lang.t("Settings"));
                            } else {
                                group.item(Page::Home, lang.t("Home")).icon(IconName::Home);
                                group
                                    .item(Page::Library, lang.t("Library"))
                                    .icon(IconName::Bookmark);
                                group
                                    .item(Page::Settings, lang.t("Settings"))
                                    .icon(IconName::Settings);
                            }
                        });
                    if changed {
                        match current {
                            Page::Home => *action = Some(Action::Home),
                            Page::Settings => *action = Some(Action::Settings),
                            _ => {}
                        }
                    }

                    // Only offered while a session is alive: returns to the running game.
                    if app.worker.is_some() {
                        let play = ui
                            .button(lang.t("Play"))
                            .icon(IconName::Play)
                            .small()
                            .outline();
                        let play = if layout.narrow {
                            play.icon_only()
                                .tooltip(lang.t("Play"))
                                .aria_label(lang.t("Play"))
                        } else {
                            play
                        };
                        if play.clicked() {
                            *action = Some(Action::PlayPage);
                        }
                    }

                    let theme_tip = lang.t("Theme");
                    let theme_icon = if t.is_dark() {
                        IconName::Sun
                    } else {
                        IconName::Moon
                    };
                    if ui
                        .button("")
                        .icon(theme_icon)
                        .icon_only()
                        .small()
                        .ghost()
                        .tooltip(theme_tip)
                        .aria_label(theme_tip)
                        .clicked()
                    {
                        *action = Some(Action::ToggleTheme);
                    }
                });
            });
        ui.container(Style::default().w_fill().h(1.0).bg(t.border));
    });
}

fn masthead(
    ui: &mut Ui<'_>,
    app: &App,
    layout: &ShelfLayout,
    query: &mut String,
    view: &mut ViewMode,
    shown_len: usize,
    action: &mut Option<Action>,
) {
    let t = app.theme;
    let lang = app.lang;
    let serif_head = i18n::lang_uses_serif(lang);
    let heading_size = if layout.compact {
        30.0
    } else if serif_head {
        46.0
    } else {
        34.0
    };
    let show_summary = !layout.compact && layout.win_w >= 620.0;
    let show_count = !layout.narrow && !layout.compact;
    let search_w = if layout.win_w >= 1100.0 {
        300.0
    } else if layout.win_w >= 760.0 {
        240.0
    } else {
        0.0
    };

    ui.column()
        .w_fill()
        .px(layout.pad)
        .pt(if layout.compact { 10.0 } else { 18.0 })
        .pb(if layout.compact { 8.0 } else { 12.0 })
        .children(|ui| {
            // ---- Row A: editorial masthead + primary actions ----------------------------
            ui.row()
                .w_fill()
                .items_end()
                .justify_between()
                .gap(12.0)
                .children(|ui| {
                    ui.column()
                        .gap(if layout.compact { 0.0 } else { 3.0 })
                        .children(|ui| {
                            if !layout.compact {
                                kicker(ui, &t);
                            }
                            ui.row().items_end().gap(7.0).children(|ui| {
                                ui.text(lang.t("Library"))
                                    .font(if serif_head { SERIF } else { FontKind::Ui })
                                    .font_weight(if serif_head {
                                        FontWeight::NORMAL
                                    } else {
                                        FontWeight::SEMIBOLD
                                    })
                                    .text_size(heading_size)
                                    .text_color(t.foreground);
                                ui.container(
                                    Style::default()
                                        .w(if serif_head { 8.0 } else { 7.0 })
                                        .h(if serif_head { 8.0 } else { 7.0 })
                                        .rounded(2.0)
                                        .bg(t.accent),
                                )
                                .mb(if serif_head {
                                    9.0
                                } else {
                                    5.0
                                });
                            });
                        });

                    ui.row().gap(8.0).items_center().children(|ui| {
                        let rescan = ui
                            .button(lang.t("Rescan"))
                            .icon(IconName::Refresh)
                            .small()
                            .outline();
                        let rescan = if layout.narrow {
                            rescan
                                .icon_only()
                                .tooltip(lang.t("Rescan library"))
                                .aria_label(lang.t("Rescan library"))
                        } else {
                            rescan
                        };
                        if rescan.clicked() {
                            *action = Some(Action::Rescan);
                        }

                        let add = ui
                            .button(lang.t("Add folder"))
                            .icon(IconName::FolderPlus)
                            .small()
                            .primary();
                        let add = if layout.narrow {
                            add.icon_only()
                                .tooltip(lang.t("Add folder"))
                                .aria_label(lang.t("Add folder"))
                        } else {
                            add
                        };
                        if add.clicked() {
                            *action = Some(Action::AddFolder);
                        }
                    });
                });

            // ---- Row B: collection summary and platform legend ---------------------------
            if show_summary {
                ui.container(Style::default().w_fill().h(1.0).bg(t.border).mt(14.0));
                ui.row()
                    .w_fill()
                    .mt(9.0)
                    .gap(12.0)
                    .items_center()
                    .justify_between()
                    .children(|ui| {
                        ui.text(i18n::library_summary(
                            lang,
                            app.library.len(),
                            app.settings.library_dirs.len(),
                        ))
                        .text_size(13.0)
                        .text_color(t.muted_foreground)
                        .truncate()
                        .w_fill();
                        ui.text("GB · GBC · GBA · SGB")
                            .mono()
                            .font_weight(FontWeight::MEDIUM)
                            .text_size(10.0)
                            .letter_spacing(1.0)
                            .text_color(t.muted_foreground);
                    });
            }

            // ---- Row C: search, grid/list toggle, result count and Open ROM -------------
            let search_mt = if layout.compact {
                8.0
            } else if show_summary {
                12.0
            } else {
                10.0
            };
            ui.row()
                .w_fill()
                .mt(search_mt)
                .gap(8.0)
                .items_center()
                .children(|ui| {
                    let placeholder = format!("{}…", lang.t("Search library"));
                    let input = ui
                        .text_input(query)
                        .placeholder(placeholder)
                        .icon(IconName::Search)
                        .clearable();
                    if search_w > 0.0 {
                        input.w(search_w);
                    } else {
                        input.w_fill();
                    }

                    ui.segmented(view)
                        .small()
                        .aria_label("View")
                        .children(|group| {
                            group
                                .item(ViewMode::Grid, lang.t("Grid"))
                                .icon(IconName::Table)
                                .icon_only()
                                .tooltip(lang.t("Grid"));
                            group
                                .item(ViewMode::List, lang.t("List"))
                                .icon(IconName::List)
                                .icon_only()
                                .tooltip(lang.t("List"));
                        });

                    if show_count && !query.trim().is_empty() {
                        ui.text(format!("{shown_len} / {}", app.library.len()))
                            .mono()
                            .text_size(10.5)
                            .text_color(t.muted_foreground);
                    }
                    if !layout.narrow {
                        ui.spacer();
                    }

                    let open = ui
                        .button(lang.t("Open ROM"))
                        .icon(IconName::Play)
                        .small()
                        .outline();
                    let open = if layout.narrow {
                        open.icon_only()
                            .tooltip(lang.t("Open ROM"))
                            .aria_label(lang.t("Open ROM"))
                    } else {
                        open
                    };
                    if open.clicked() {
                        *action = Some(Action::OpenRom);
                    }
                });
        });
}

fn kicker(ui: &mut Ui<'_>, t: &Theme) {
    ui.row().gap(7.0).items_center().children(|ui| {
        ui.container(Style::default().w(6.0).h(6.0).rounded(1.5).bg(t.accent));
        ui.text("COLLECTION")
            .mono()
            .font_weight(FontWeight::SEMIBOLD)
            .text_size(10.5)
            .letter_spacing(1.5)
            .text_color(t.muted_foreground);
    });
}

fn footer(ui: &mut Ui<'_>, app: &App, layout: &ShelfLayout) {
    let t = app.theme;
    let lang = app.lang;
    ui.column().w_fill().children(|ui| {
        ui.container(Style::default().w_fill().h(1.0).bg(t.border));
        ui.row()
            .w_fill()
            .px(layout.pad)
            .py(8.0)
            .gap(6.0)
            .items_center()
            .children(|ui| {
                ui.icon(IconName::Info)
                    .size(12.0)
                    .text_color(t.muted_foreground);
                ui.text(lang.t(
                    "Folders can be added or removed in Settings. Titles come from the ROM header.",
                ))
                .text_size(11.0)
                .text_color(t.muted_foreground)
                .truncate()
                .w_fill();
                ui.text("MIYU · POCKET LIBRARY")
                    .mono()
                    .font_weight(FontWeight::MEDIUM)
                    .text_size(9.0)
                    .letter_spacing(1.2)
                    .text_color(t.muted_foreground);
            });
    });
}

// ---------------------------------------------------------------------------
// Shelf: virtualized grid (rows of cover cards) and virtualized list
// ---------------------------------------------------------------------------

#[allow(clippy::too_many_arguments)]
fn shelf(
    ui: &mut Ui<'_>,
    app: &App,
    layout: &ShelfLayout,
    shown: &[usize],
    view: &ViewMode,
    query: &str,
    action: &mut Option<Action>,
) {
    let recent: HashMap<String, u64> = app
        .recent
        .iter()
        .map(|entry| (path_key(&entry.path), entry.last_played))
        .collect();
    let now = now_unix();
    let allow_add = query.trim().is_empty();

    match view {
        ViewMode::Grid => {
            let tiles = shown.len() + if allow_add { 1 } else { 0 };
            let rows = tiles.div_ceil(layout.cols.max(1));
            // The key resets the scroll position when the query, result count or mode changes,
            // and keeps a separate scroll offset for each search.
            ui.key(("library-grid", query, allow_add, shown.len()), |ui| {
                ui.list(rows)
                    .row_height(layout.row_h)
                    .fill()
                    .show(|ui, row| {
                        ui.row()
                            .w_fill()
                            .h(layout.row_h)
                            .px(layout.pad)
                            .gap(layout.gap)
                            .items_start()
                            .children(|ui| {
                                for col in 0..layout.cols {
                                    let slot = row * layout.cols + col;
                                    if let Some(&index) = shown.get(slot) {
                                        let game = &app.library[index];
                                        let played = recent.get(&path_key(&game.path)).copied();
                                        game_card(
                                            ui,
                                            app,
                                            layout,
                                            game,
                                            index,
                                            played,
                                            now,
                                            &mut *action,
                                        );
                                    } else if allow_add && slot == shown.len() {
                                        add_tile(ui, app, layout, &mut *action);
                                    } else {
                                        // Empty slot keeps the last row's columns aligned.
                                        ui.container(Style::default().w(layout.card_w));
                                    }
                                }
                            });
                    });
            });
        }
        ViewMode::List => {
            let rows = shown.len() + if allow_add { 1 } else { 0 };
            ui.key(("library-list", query, allow_add, shown.len()), |ui| {
                ui.list(rows).row_height(LIST_ROW_H).fill().show(|ui, row| {
                    if let Some(&index) = shown.get(row) {
                        let game = &app.library[index];
                        let played = recent.get(&path_key(&game.path)).copied();
                        list_row(ui, app, layout, game, index, played, now, &mut *action);
                    } else if allow_add {
                        add_list_row(ui, app, layout, &mut *action);
                    }
                });
            });
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn game_card(
    ui: &mut Ui<'_>,
    app: &App,
    layout: &ShelfLayout,
    game: &GameInfo,
    index: usize,
    played: Option<u64>,
    now: u64,
    action: &mut Option<Action>,
) {
    let t = app.theme;
    let lang = app.lang;
    let spec = CoverSpec::for_game(game, index);
    let title = display_title(&game.title);
    let serif_title = uses_serif(&title);
    let title_kind = if serif_title { SERIF } else { FontKind::Ui };
    let title_size = if serif_title { 23.0 } else { 15.0 };
    let title_weight = if serif_title {
        FontWeight::NORMAL
    } else {
        FontWeight::SEMIBOLD
    };
    let filename = display_filename(&game.path);
    let size = format_size(game.size);
    let platform = game.platform.short();
    let play_label = lang.t("Play");

    let card_style = Style::column()
        .w(layout.card_w)
        .h(layout.card_h)
        .p(CARD_PAD)
        .rounded(16.0)
        .bg(t.surface)
        .border(1.0, t.border)
        .shadow(8, 2, t.shadow);
    let (_, resp) = ui
        .container(card_style)
        .hover(move |s| {
            s.bg(t.surface.mix(t.accent, 0.06))
                .border(1.0, t.accent)
                .shadow(18, 6, t.shadow)
        })
        .active(move |s| s.bg(t.surface.mix(t.accent, 0.10)))
        .children_with_response(|ui| {
            cover_plate(ui, &spec, layout.cover_w, layout.cover_h, COVER_RADIUS);

            ui.row()
                .w_fill()
                .h(28.0)
                .mt(8.0)
                .gap(6.0)
                .items_center()
                .children(|ui| {
                    ui.text(title)
                        .font(title_kind)
                        .font_weight(title_weight)
                        .text_size(title_size)
                        .text_color(t.foreground)
                        .truncate()
                        .w_fill();
                    if ui
                        .button("")
                        .icon(IconName::Play)
                        .icon_only()
                        .small()
                        .primary()
                        .tooltip(play_label)
                        .aria_label(play_label)
                        .clicked()
                    {
                        *action = Some(Action::PlayGame(index));
                    }
                });

            ui.row()
                .w_fill()
                .h(18.0)
                .mt(5.0)
                .gap(6.0)
                .items_center()
                .children(|ui| {
                    platform_tag(ui, &t, platform);
                    ui.text(size)
                        .mono()
                        .text_size(10.5)
                        .text_color(t.muted_foreground);
                    if let Some(ts) = played {
                        recent_dot(ui, &t);
                        ui.text(i18n::relative_time(lang, now.saturating_sub(ts)))
                            .text_size(10.5)
                            .text_color(t.muted_foreground)
                            .truncate()
                            .w_fill();
                    }
                });

            ui.row()
                .w_fill()
                .h(15.0)
                .mt(5.0)
                .gap(6.0)
                .items_center()
                .children(|ui| {
                    ui.text(filename)
                        .mono()
                        .text_size(10.0)
                        .text_color(t.muted_foreground)
                        .truncate()
                        .w_fill();
                });
        });
    if resp.hovered() {
        ui.set_cursor(CursorIcon::Pointer);
    }
    if resp.clicked() {
        *action = Some(Action::PlayGame(index));
    }
}

#[allow(clippy::too_many_arguments)]
fn list_row(
    ui: &mut Ui<'_>,
    app: &App,
    layout: &ShelfLayout,
    game: &GameInfo,
    index: usize,
    played: Option<u64>,
    now: u64,
    action: &mut Option<Action>,
) {
    let t = app.theme;
    let lang = app.lang;
    let spec = CoverSpec::for_game(game, index);
    let title = display_title(&game.title);
    let serif_title = uses_serif(&title);
    let title_kind = if serif_title { SERIF } else { FontKind::Ui };
    let title_size = if serif_title { 17.0 } else { 14.0 };
    let title_weight = if serif_title {
        FontWeight::NORMAL
    } else {
        FontWeight::SEMIBOLD
    };
    let filename = display_filename(&game.path);
    let size = format_size(game.size);
    let platform = game.platform.short();
    let play_label = lang.t("Play");

    let row_style = Style::row()
        .w_fill()
        .h(64.0)
        .px(12.0)
        .gap(12.0)
        .items_center()
        .rounded(12.0)
        .bg(t.surface)
        .border(1.0, t.border);
    ui.container(
        Style::row()
            .w_fill()
            .h(LIST_ROW_H)
            .px(layout.pad)
            .items_center(),
    )
    .children(|ui| {
        let (_, resp) = ui
            .container(row_style)
            .hover(move |s| {
                s.bg(t.surface.mix(t.accent, 0.06))
                    .border(1.0, t.accent)
                    .shadow(12, 3, t.shadow)
            })
            .active(move |s| s.bg(t.surface.mix(t.accent, 0.10)))
            .children_with_response(|ui| {
                // Miniature of the same cover: palette, monogram and title band.
                let field = palette(&spec).field;
                ui.container(
                    Style::default()
                        .w(36.0)
                        .h(44.0)
                        .rounded(7.0)
                        .overflow_hidden()
                        .bg(Color::hex(field)),
                )
                .children(|ui| {
                    ui.canvas(36.0, 44.0)
                        .pointer_events_none()
                        .paint(|p| paint_thumb(p, 36.0, 44.0, &spec));
                });

                ui.column().w_fill().gap(3.0).children(|ui| {
                    ui.row().w_fill().gap(8.0).items_center().children(|ui| {
                        ui.text(title)
                            .font(title_kind)
                            .font_weight(title_weight)
                            .text_size(title_size)
                            .text_color(t.foreground)
                            .truncate()
                            .w_fill();
                        if let Some(ts) = played {
                            recent_dot(ui, &t);
                            ui.text(i18n::relative_time(lang, now.saturating_sub(ts)))
                                .text_size(11.0)
                                .text_color(t.muted_foreground);
                        }
                    });
                    ui.row().w_fill().gap(7.0).items_center().children(|ui| {
                        platform_tag(ui, &t, platform);
                        ui.text(size)
                            .mono()
                            .text_size(10.5)
                            .text_color(t.muted_foreground);
                        ui.text(filename)
                            .mono()
                            .text_size(10.5)
                            .text_color(t.muted_foreground)
                            .truncate()
                            .w_fill();
                    });
                });

                if ui
                    .button("")
                    .icon(IconName::Play)
                    .icon_only()
                    .small()
                    .primary()
                    .tooltip(play_label)
                    .aria_label(play_label)
                    .clicked()
                {
                    *action = Some(Action::PlayGame(index));
                }
            });
        if resp.hovered() {
            ui.set_cursor(CursorIcon::Pointer);
        }
        if resp.clicked() {
            *action = Some(Action::PlayGame(index));
        }
    });
}

/// The dashed open slot at the end of the grid: the same Add folder action as the header.
fn add_tile(ui: &mut Ui<'_>, app: &App, layout: &ShelfLayout, action: &mut Option<Action>) {
    let t = app.theme;
    let lang = app.lang;
    let add_style = Style::column()
        .w(layout.card_w)
        .h(layout.card_h)
        .items_center()
        .justify_center()
        .gap(10.0)
        .rounded(16.0)
        .border(1.0, t.border_strong)
        .border_dashed()
        .bg(t.surface.mix(t.background, 0.35));
    let (_, resp) = ui
        .container(add_style)
        .hover(move |s| s.border(1.0, t.accent).bg(t.surface))
        .active(move |s| s.bg(t.muted))
        .children_with_response(|ui| {
            ui.container(
                Style::row()
                    .w(44.0)
                    .h(44.0)
                    .rounded(22.0)
                    .bg(t.accent)
                    .items_center()
                    .justify_center(),
            )
            .children(|ui| {
                ui.icon(IconName::FolderPlus)
                    .size(18.0)
                    .text_color(t.accent_foreground);
            });
            ui.text(lang.t("Add folder"))
                .font_weight(FontWeight::SEMIBOLD)
                .text_size(13.5)
                .text_color(t.foreground);
        });
    if resp.hovered() {
        ui.set_cursor(CursorIcon::Pointer);
    }
    if resp.clicked() {
        *action = Some(Action::AddFolder);
    }
}

/// Add-folder row for the list view.
fn add_list_row(ui: &mut Ui<'_>, app: &App, layout: &ShelfLayout, action: &mut Option<Action>) {
    let t = app.theme;
    let lang = app.lang;
    let add_style = Style::row()
        .w_fill()
        .h(64.0)
        .px(14.0)
        .gap(12.0)
        .items_center()
        .rounded(12.0)
        .border(1.0, t.border_strong)
        .border_dashed()
        .bg(t.surface.mix(t.background, 0.35));
    ui.container(
        Style::row()
            .w_fill()
            .h(LIST_ROW_H)
            .px(layout.pad)
            .items_center(),
    )
    .children(|ui| {
        let (_, resp) = ui
            .container(add_style)
            .hover(move |s| s.border(1.0, t.accent).bg(t.surface))
            .active(move |s| s.bg(t.muted))
            .children_with_response(|ui| {
                ui.container(
                    Style::row()
                        .w(34.0)
                        .h(34.0)
                        .rounded(17.0)
                        .bg(t.accent)
                        .items_center()
                        .justify_center(),
                )
                .children(|ui| {
                    ui.icon(IconName::FolderPlus)
                        .size(15.0)
                        .text_color(t.accent_foreground);
                });
                ui.text(lang.t("Add folder"))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_size(13.5)
                    .text_color(t.foreground);
            });
        if resp.hovered() {
            ui.set_cursor(CursorIcon::Pointer);
        }
        if resp.clicked() {
            *action = Some(Action::AddFolder);
        }
    });
}

// ---------------------------------------------------------------------------
// Empty states
// ---------------------------------------------------------------------------

fn empty_library(ui: &mut Ui<'_>, app: &App, layout: &ShelfLayout, action: &mut Option<Action>) {
    let t = app.theme;
    let lang = app.lang;
    let serif = i18n::lang_uses_serif(lang);
    let heading_size = if layout.compact {
        28.0
    } else if serif {
        44.0
    } else {
        32.0
    };
    let show_specimen = !layout.compact && layout.win_w >= 1040.0;

    ui.scroll().fill().children(|ui| {
        ui.column()
            .w_fill()
            .px(layout.pad)
            .pt(if layout.compact { 12.0 } else { 34.0 })
            .pb(28.0)
            .children(|ui| {
                ui.row()
                    .w_fill()
                    .items_center()
                    .justify_between()
                    .gap(36.0)
                    .children(|ui| {
                        ui.column()
                            .w_fill()
                            .max_w(620.0)
                            .children(|ui| {
                                ui.row().items_end().gap(7.0).children(|ui| {
                                    ui.text(lang.t("Your library is empty"))
                                        .font(if serif { SERIF } else { FontKind::Ui })
                                        .font_weight(if serif {
                                            FontWeight::NORMAL
                                        } else {
                                            FontWeight::SEMIBOLD
                                        })
                                        .text_size(heading_size)
                                        .text_color(t.foreground);
                                    ui.container(
                                        Style::default()
                                            .w(if serif { 8.0 } else { 6.0 })
                                            .h(if serif { 8.0 } else { 6.0 })
                                            .rounded(2.0)
                                            .bg(t.accent),
                                    )
                                    .mb(if serif { 8.0 } else { 5.0 });
                                });
                                ui.container(
                                    Style::default().max_w(460.0).mt(12.0),
                                )
                                .children(|ui| {
                                    ui.text(lang.t(
                                        "Add a folder and Miyu will scan it for .gb, .gbc and .gba files. Folders are remembered for the next launch.",
                                    ))
                                    .text_size(14.0)
                                    .line_height(23.0)
                                    .text_color(t.muted_foreground);
                                });
                                ui.row()
                                    .gap(10.0)
                                    .items_center()
                                    .mt(22.0)
                                    .children(|ui| {
                                        if ui
                                            .button(lang.t("Add folder"))
                                            .icon(IconName::FolderPlus)
                                            .primary()
                                            .large()
                                            .clicked()
                                        {
                                            *action = Some(Action::AddFolder);
                                        }
                                        if ui
                                            .button(lang.t("Open a ROM"))
                                            .icon(IconName::Play)
                                            .outline()
                                            .large()
                                            .clicked()
                                        {
                                            *action = Some(Action::OpenRom);
                                        }
                                    });
                            });

                        if show_specimen {
                            specimen_shelf(ui, &t);
                        }
                    });
            });
    });
}

fn empty_search(ui: &mut Ui<'_>, app: &App, layout: &ShelfLayout, query: &mut String) {
    let t = app.theme;
    let lang = app.lang;
    let serif = i18n::lang_uses_serif(lang);
    ui.scroll().fill().children(|ui| {
        ui.column()
            .w_fill()
            .px(layout.pad)
            .py(if layout.compact { 20.0 } else { 46.0 })
            .gap(10.0)
            .items_center()
            .children(|ui| {
                ui.container(
                    Style::row()
                        .w(52.0)
                        .h(52.0)
                        .rounded(26.0)
                        .bg(t.muted)
                        .items_center()
                        .justify_center(),
                )
                .children(|ui| {
                    ui.icon(IconName::Search)
                        .size(21.0)
                        .text_color(t.muted_foreground);
                });
                ui.text(app.lang.t("No games match your search"))
                    .font(if serif { SERIF } else { FontKind::Ui })
                    .font_weight(if serif {
                        FontWeight::NORMAL
                    } else {
                        FontWeight::SEMIBOLD
                    })
                    .text_size(if layout.compact { 26.0 } else { 30.0 })
                    .text_color(t.foreground);
                ui.text(app.lang.t("Try another title, platform or file name."))
                    .text_size(13.0)
                    .text_color(t.muted_foreground);
                if ui
                    .button(app.lang.t("Clear search"))
                    .icon(IconName::Close)
                    .outline()
                    .small()
                    .clicked()
                {
                    query.clear();
                }
                ui.text(format!("Searching {} titles", app.library.len()))
                    .mono()
                    .text_size(10.0)
                    .text_color(t.muted_foreground)
                    .mt(4.0);
            });
    });
}

/// Decorative specimen shelf for the empty state: three typographic covers resting on an ink
/// rail, painted by the same cover painter as real games.
fn specimen_shelf(ui: &mut Ui<'_>, t: &Theme) {
    let specs = specimen_specs();
    let plates: [(f32, f32, f32, f32, usize); 3] = [
        (14.0, 72.0, 112.0, 140.0, 0),
        (148.0, 42.0, 132.0, 165.0, 1),
        (304.0, 76.0, 112.0, 140.0, 2),
    ];
    ui.container(Style::default().w(430.0).h(244.0))
        .children(|ui| {
            for (left, top, w, h, idx) in plates {
                ui.container(Style::default().absolute().left(left).top(top))
                    .children(|ui| {
                        cover_plate(ui, &specs[idx], w, h, 12.0);
                    });
            }
            ui.container(
                Style::default()
                    .absolute()
                    .left(0.0)
                    .top(218.0)
                    .w(430.0)
                    .h(3.0)
                    .rounded(1.5)
                    .bg(t.foreground),
            );
            ui.container(
                Style::default()
                    .absolute()
                    .left(0.0)
                    .top(224.0)
                    .w(430.0)
                    .h(1.0)
                    .bg(t.border_strong),
            );
            ui.container(
                Style::default()
                    .absolute()
                    .left(0.0)
                    .top(230.0)
                    .w(8.0)
                    .h(8.0)
                    .rounded(2.0)
                    .bg(t.accent),
            );
        });
}

fn specimen_specs() -> [CoverSpec; 3] {
    [
        CoverSpec {
            palette: 0,
            template: 0,
            seed: 0xA11CE,
            display: "POCKET".to_string(),
            platform: "GB",
            corner: "NO. 01".to_string(),
            serif: true,
        },
        CoverSpec {
            palette: 1,
            template: 4,
            seed: 0xB0B,
            display: "LIBRARY".to_string(),
            platform: "GBC",
            corner: "NO. 02".to_string(),
            serif: true,
        },
        CoverSpec {
            palette: 7,
            template: 2,
            seed: 0xC0FFEE,
            display: "MIYU".to_string(),
            platform: "GBA",
            corner: "NO. 03".to_string(),
            serif: true,
        },
    ]
}

// ---------------------------------------------------------------------------
// Small atoms and toast
// ---------------------------------------------------------------------------

fn platform_tag(ui: &mut Ui<'_>, t: &Theme, label: &str) {
    ui.container(
        Style::row()
            .h(18.0)
            .px(5.0)
            .items_center()
            .rounded(4.0)
            .border(1.0, t.border_strong),
    )
    .children(|ui| {
        ui.text(label)
            .mono()
            .font_weight(FontWeight::SEMIBOLD)
            .text_size(9.5)
            .text_color(t.muted_foreground);
    });
}

fn recent_dot(ui: &mut Ui<'_>, t: &Theme) {
    ui.container(Style::default().w(5.0).h(5.0).rounded(2.5).bg(t.accent));
}

/// The same transient toast the player draws, so Library actions confirm themselves here too.
fn render_toast(app: &App, ui: &mut Ui<'_>) {
    let Some(toast) = &app.toast else {
        return;
    };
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

// ---------------------------------------------------------------------------
// Search and path helpers
// ---------------------------------------------------------------------------

fn filter_games(library: &[GameInfo], query: &str) -> Vec<usize> {
    let needle = query.trim().to_lowercase();
    if needle.is_empty() {
        return (0..library.len()).collect();
    }
    library
        .iter()
        .enumerate()
        .filter(|(_, game)| game_matches(game, &needle))
        .map(|(index, _)| index)
        .collect()
}

fn game_matches(game: &GameInfo, needle_lower: &str) -> bool {
    if game.title.to_lowercase().contains(needle_lower) {
        return true;
    }
    if display_title(&game.title)
        .to_lowercase()
        .contains(needle_lower)
    {
        return true;
    }
    if display_filename(&game.path)
        .to_lowercase()
        .contains(needle_lower)
    {
        return true;
    }
    if game.platform.short().to_lowercase().contains(needle_lower)
        || game.platform.long().to_lowercase().contains(needle_lower)
    {
        return true;
    }
    if let Some(code) = &game.game_code {
        if code.to_lowercase().contains(needle_lower) {
            return true;
        }
    }
    false
}

/// Case-insensitive path text used to match recent entries to shelf games without touching the
/// filesystem. Both paths come from the same scan / dialog, so a lowercased comparison is enough.
fn path_key(path: &Path) -> String {
    path.to_string_lossy().to_lowercase()
}

// ---------------------------------------------------------------------------
// Typographic cover plates
// ---------------------------------------------------------------------------

/// A cover palette: a flat field, a deep title band and bold inks.
struct CoverPalette {
    field: u32,
    band: u32,
    accent: u32,
    accent2: u32,
    title: u32,
    tag_bg: u32,
    tag_fg: u32,
    meta: u32,
    rule: u32,
}

const COVER_PALETTES: [CoverPalette; 8] = [
    // 0 · Ember Dusk
    CoverPalette {
        field: 0x2B1A2E,
        band: 0x180E1B,
        accent: 0xE85A2A,
        accent2: 0xF2B56A,
        title: 0xFBF3E5,
        tag_bg: 0x180E1B,
        tag_fg: 0xF2B56A,
        meta: 0xF2B56A,
        rule: 0xE85A2A,
    },
    // 1 · Cobalt Night
    CoverPalette {
        field: 0x203069,
        band: 0x121A40,
        accent: 0xF0A8B8,
        accent2: 0xF5E9D2,
        title: 0xFBF3E5,
        tag_bg: 0x121A40,
        tag_fg: 0xF5E9D2,
        meta: 0xF0A8B8,
        rule: 0xF0A8B8,
    },
    // 2 · Moss & Mustard
    CoverPalette {
        field: 0x263B2B,
        band: 0x14241A,
        accent: 0xDCC469,
        accent2: 0xF0E4C8,
        title: 0xF8F0DE,
        tag_bg: 0x14241A,
        tag_fg: 0xDCC469,
        meta: 0xDCC469,
        rule: 0xDCC469,
    },
    // 3 · Rust & Sand
    CoverPalette {
        field: 0x3D2016,
        band: 0x24110B,
        accent: 0xE28A52,
        accent2: 0xF3D9A8,
        title: 0xFBF0DA,
        tag_bg: 0x24110B,
        tag_fg: 0xF3D9A8,
        meta: 0xF3D9A8,
        rule: 0xE28A52,
    },
    // 4 · Ink & Vermilion
    CoverPalette {
        field: 0x1D1916,
        band: 0x0D0B0A,
        accent: 0xF0602F,
        accent2: 0xF3E8D2,
        title: 0xF7F0E3,
        tag_bg: 0x0D0B0A,
        tag_fg: 0xF3E8D2,
        meta: 0xF3E8D2,
        rule: 0xF0602F,
    },
    // 5 · Lagoon
    CoverPalette {
        field: 0x0F323A,
        band: 0x082127,
        accent: 0x7FC8B8,
        accent2: 0xF1DFB3,
        title: 0xF7F0E0,
        tag_bg: 0x082127,
        tag_fg: 0x7FC8B8,
        meta: 0xF1DFB3,
        rule: 0xF1DFB3,
    },
    // 6 · Rosewood
    CoverPalette {
        field: 0x3C2031,
        band: 0x24121E,
        accent: 0xE8A15C,
        accent2: 0xF2D5C4,
        title: 0xFBF0E5,
        tag_bg: 0x24121E,
        tag_fg: 0xE8A15C,
        meta: 0xF2D5C4,
        rule: 0xE8A15C,
    },
    // 7 · Cream Press (a printed-paper cover: ink and vermilion on cream)
    CoverPalette {
        field: 0xE9D9B8,
        band: 0x1D1A17,
        accent: 0x1D1A17,
        accent2: 0xC4451C,
        title: 0xF7F0E3,
        tag_bg: 0x1D1A17,
        tag_fg: 0xF7F0E3,
        meta: 0x1D1A17,
        rule: 0xC4451C,
    },
];

fn palette(spec: &CoverSpec) -> &'static CoverPalette {
    &COVER_PALETTES[spec.palette % COVER_PALETTES.len()]
}

/// Everything the cover painter needs for one plate.
struct CoverSpec {
    palette: usize,
    template: usize,
    seed: u64,
    display: String,
    platform: &'static str,
    corner: String,
    serif: bool,
}

impl CoverSpec {
    fn for_game(game: &GameInfo, index: usize) -> CoverSpec {
        let hash = hash_game(game);
        let display = cover_label(&game.title);
        let serif = uses_serif(&display);
        let corner = game
            .game_code
            .clone()
            .filter(|code| !code.is_empty())
            .unwrap_or_else(|| format!("NO. {:02}", index + 1));
        CoverSpec {
            palette: (hash % COVER_PALETTES.len() as u64) as usize,
            template: ((hash >> 9) % 6) as usize,
            seed: hash ^ 0x9E37_79B9_7F4A_7C15,
            display,
            platform: game.platform.short(),
            corner,
            serif,
        }
    }
}

/// FNV-1a over the title and path: stable across launches and platforms.
fn hash_game(game: &GameInfo) -> u64 {
    let mut hash: u64 = 0xCBF2_9CE4_8422_2325;
    let path = game.path.to_string_lossy();
    for byte in game
        .title
        .as_bytes()
        .iter()
        .chain(std::iter::once(&0u8))
        .chain(path.as_bytes().iter())
    {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0000_0100_0000_01B3);
    }
    hash
}

/// Small deterministic PRNG (xorshift64) for marks inside a cover.
struct CoverRng(u64);

impl CoverRng {
    fn new(seed: u64) -> CoverRng {
        CoverRng(seed | 1)
    }

    fn next(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn unit(&mut self) -> f32 {
        (self.next() >> 40) as f32 / (1u64 << 24) as f32
    }
}

/// Latin-script copy uses Instrument Serif; CJK and Cyrillic copy falls back to the UI sans so
/// the display face never renders tofu.
fn uses_serif(text: &str) -> bool {
    !text.is_empty()
        && text.chars().all(|ch| {
            ch.is_ascii()
                || ('\u{00A0}'..='\u{024F}').contains(&ch)
                || ('\u{2000}'..='\u{206F}').contains(&ch)
        })
}

/// ROM headers and file stems sometimes arrive as lowercase slugs. Present them as shelf
/// titles rather than raw filenames.
fn display_title(title: &str) -> String {
    let trimmed = title.trim();
    if trimmed.is_empty() {
        return "Untitled".to_string();
    }
    if trimmed.is_ascii() {
        let head = trimmed.split('-').next().unwrap_or(trimmed).trim();
        if trimmed.chars().any(|c| c.is_ascii_lowercase()) || trimmed.contains('-') {
            return head.to_uppercase();
        }
    }
    trimmed.to_string()
}

/// The short, title-cased label printed on the cover plate.
fn cover_label(title: &str) -> String {
    let base = display_title(title);
    let upper = base.to_ascii_uppercase();
    if upper.contains("KORO") {
        return "KORO".to_string();
    }
    if upper.contains("BALATRO") {
        return "Balatro".to_string();
    }
    if upper.contains("POK") && upper.contains("FIRE") {
        return "Fire".to_string();
    }
    let short = cover_display(&base);
    if uses_serif(&short) {
        let mut chars = short.chars();
        match chars.next() {
            Some(first) => {
                let mut out = first.to_uppercase().collect::<String>();
                out.push_str(&chars.as_str().to_lowercase());
                out
            }
            None => short,
        }
    } else {
        short
    }
}

/// The big word on the cover: short titles show in full, long ones are edited down to the most
/// distinctive word so the display line stays large.
fn cover_display(title: &str) -> String {
    let title = title.trim();
    if title.is_empty() {
        return "?".to_string();
    }
    if !uses_serif(title) {
        let mut out: String = title.chars().take(6).collect();
        if title.chars().count() > 6 {
            out.push('…');
        }
        return out;
    }
    if title.chars().count() <= 9 {
        return title.to_string();
    }
    const STOPWORDS: [&str; 16] = [
        "THE", "OF", "AND", "A", "AN", "DE", "LA", "LE", "EL", "EN", "DER", "DIE", "DAS", "IL",
        "I", "E",
    ];
    let words: Vec<&str> = title.split_whitespace().collect();
    if words.len() > 1 {
        for word in words.iter().rev() {
            let clean: String = word
                .trim_matches(|ch: char| !ch.is_alphanumeric())
                .to_string();
            let count = clean.chars().count();
            if count >= 4
                && !STOPWORDS
                    .iter()
                    .any(|stop| clean.eq_ignore_ascii_case(stop))
            {
                return clean.chars().take(11).collect();
            }
        }
    }
    title.chars().take(11).collect()
}

fn cover_title_size(display: &str, serif: bool, cover_w: f32) -> f32 {
    let scale = (cover_w / 190.0).clamp(0.74, 1.22);
    let len = display.chars().count();
    if !serif {
        let base = if len <= 3 {
            30.0
        } else if len <= 5 {
            24.0
        } else {
            21.0
        };
        return (base * scale).round();
    }
    let base = match len {
        0..=3 => 44.0,
        4 => 40.0,
        5..=6 => 36.0,
        7..=8 => 30.0,
        9..=10 => 26.0,
        _ => 23.0,
    };
    (base * scale).round()
}

fn cover_font(serif: bool, size: f32) -> Font {
    if serif {
        Font::new(SERIF, size)
    } else {
        Font::new(FontKind::Ui, size).weight(FontWeight::SEMIBOLD)
    }
}

/// A rounded, clipped cover plate painted by the cover painter.
fn cover_plate(ui: &mut Ui<'_>, spec: &CoverSpec, w: f32, h: f32, radius: f32) {
    let field = palette(spec).field;
    ui.container(
        Style::default()
            .w(w)
            .h(h)
            .rounded(radius)
            .overflow_hidden()
            .bg(Color::hex(field)),
    )
    .children(|ui| {
        ui.canvas(w, h)
            .pointer_events_none()
            .paint(|p| paint_cover(p, w, h, spec));
    });
}

/// Paints one complete cover: field, artwork, platform and code tags, title band and title.
fn paint_cover(p: &mut Painter<'_>, w: f32, h: f32, spec: &CoverSpec) {
    let pal = palette(spec);
    let band_h = (h * 0.32).clamp(48.0, 80.0).min(h * 0.45);
    let art_h = (h - band_h).max(1.0);

    p.rect(Rect::new(0.0, 0.0, w, h), Color::hex(pal.field));

    let mut rng = CoverRng::new(spec.seed);
    let star_count = 3 + (rng.next() % 3) as usize;
    paint_stars(p, w, art_h, pal, &mut rng, star_count);
    paint_art(
        p,
        spec.template % 6,
        w,
        art_h,
        pal,
        &mut rng,
        &spec.display,
        spec.serif,
    );

    // Small tags: platform on the left, game code or shelf number on the right.
    if w >= 100.0 {
        paint_tag(p, w, false, spec.platform, pal);
        paint_tag(p, w, true, &spec.corner, pal);
    }

    // Deep title band with a short rule and a registration mark.
    p.rect(Rect::new(0.0, art_h, w, band_h), Color::hex(pal.band));
    let pad = 12.0;
    p.rounded(
        Rect::new(pad, art_h + 6.0, 20.0, 2.0),
        1.0,
        Color::hex(pal.rule),
    );
    let ornament = w >= 150.0;
    if ornament {
        let s = 15.0;
        let ox = w - pad - s;
        let oy = art_h + band_h - 8.0 - s;
        p.rounded(
            Rect::new(ox, oy, s, s),
            3.0,
            Color::hex(pal.rule).alpha(0.7),
        );
        p.rounded(
            Rect::new(ox + 1.0, oy + 1.0, s - 2.0, s - 2.0),
            2.0,
            Color::hex(pal.band),
        );
        p.rounded(
            Rect::new(ox + 5.0, oy + 5.0, 5.0, 5.0),
            1.0,
            Color::hex(pal.rule),
        );
    }

    // Title: shrink until it fits beside the ornament, then sit on the band's lower edge.
    let mut size = cover_title_size(&spec.display, spec.serif, w);
    let max_w = (w - 2.0 * pad - if ornament { 22.0 } else { 0.0 }).max(20.0);
    let mut font = cover_font(spec.serif, size);
    while size > 9.0 && p.measure(font, &spec.display) > max_w {
        size -= 1.0;
        font = cover_font(spec.serif, size);
    }
    let line_h = size * 1.12;
    let title_top = (art_h + band_h - 7.0 - line_h).max(art_h + 13.0);
    p.text(font, (pad, title_top), &spec.display, Color::hex(pal.title));
}

fn paint_tag(p: &mut Painter<'_>, w: f32, right: bool, text: &str, pal: &CoverPalette) {
    let font = Font::mono(9.5).weight(FontWeight::SEMIBOLD);
    let text_w = p.measure(font, text);
    let bw = text_w + 12.0;
    let x = if right { w - 9.0 - bw } else { 9.0 };
    p.rounded(Rect::new(x, 9.0, bw, 20.0), 5.0, Color::hex(pal.tag_bg));
    p.text(font, (x + 6.0, 13.0), text, Color::hex(pal.tag_fg));
}

/// A miniature cover for list rows: field, oversized initial, title band and rule.
fn paint_thumb(p: &mut Painter<'_>, w: f32, h: f32, spec: &CoverSpec) {
    let pal = palette(spec);
    p.rect(Rect::new(0.0, 0.0, w, h), Color::hex(pal.field));
    let initial: String = spec
        .display
        .chars()
        .find(|ch| ch.is_alphanumeric())
        .unwrap_or('M')
        .to_string();
    let font = if spec.serif {
        Font::new(SERIF, h * 0.46).italic()
    } else {
        Font::new(FontKind::Ui, h * 0.42).bold()
    };
    let tw = p.measure(font, &initial);
    p.text(
        font,
        ((w - tw) / 2.0, h * 0.12),
        &initial,
        Color::hex(pal.accent),
    );
    p.rect(Rect::new(0.0, h * 0.72, w, h * 0.28), Color::hex(pal.band));
    p.rounded(
        Rect::new(w * 0.18, h * 0.82, w * 0.34, 2.0),
        1.0,
        Color::hex(pal.rule),
    );
}

fn fill_rect(p: &mut Painter<'_>, x: f32, y: f32, w: f32, h: f32, color: u32) {
    p.rect(Rect::new(x, y, w, h), Color::hex(color));
}

fn fill_dot(p: &mut Painter<'_>, x: f32, y: f32, d: f32, color: u32) {
    p.rounded(Rect::new(x, y, d, d), d / 2.0, Color::hex(color));
}

/// A handful of pixel stars and crosses scattered over the upper field.
fn paint_stars(
    p: &mut Painter<'_>,
    w: f32,
    h: f32,
    pal: &CoverPalette,
    rng: &mut CoverRng,
    count: usize,
) {
    for _ in 0..count {
        let x = w * (0.07 + rng.unit() * 0.84);
        let y = h * (0.24 + rng.unit() * 0.42);
        let size = 2.5 + rng.unit() * 3.5;
        if rng.next() % 3 == 0 {
            let big = size * 2.2;
            let arm = (big / 3.0).max(1.5);
            fill_rect(p, x + (big - arm) * 0.5, y, arm, big, pal.meta);
            fill_rect(p, x, y + (big - arm) * 0.5, big, arm, pal.meta);
        } else {
            fill_rect(p, x, y, size, size, pal.meta);
        }
    }
}

/// Six flat compositions, all built from rectangles, circles and one display glyph.
fn paint_art(
    p: &mut Painter<'_>,
    template: usize,
    w: f32,
    h: f32,
    pal: &CoverPalette,
    rng: &mut CoverRng,
    display: &str,
    serif: bool,
) {
    match template % 6 {
        // 0 · Rising sun over a stepped ridge.
        0 => {
            let d = w * 0.64;
            let left = w * 0.46;
            let top = h * 0.16;
            fill_dot(p, left, top, d, pal.accent);
            fill_rect(p, 0.0, top + d * 0.42, w, h * 0.075, pal.field);
            fill_rect(p, 0.0, top + d * 0.63, w, h * 0.045, pal.field);
            fill_rect(p, 0.0, h * 0.80, w, (h * 0.024).max(2.0), pal.accent2);
            fill_rect(p, 0.0, h * 0.86, w * 0.46, h * 0.14, pal.band);
            fill_rect(p, w * 0.46, h * 0.90, w * 0.26, h * 0.10, pal.band);
            fill_rect(p, w * 0.72, h * 0.84, w * 0.28, h * 0.16, pal.band);
        }
        // 1 · Orbit: a large ring around a solid core.
        1 => {
            let d = w * 0.66;
            let left = w * 0.36;
            let top = h * 0.12;
            p.circle(
                (left + d / 2.0, top + d / 2.0),
                d / 2.0,
                2.0,
                Color::hex(pal.accent2),
            );
            fill_dot(p, left + d * 0.36, top + d * 0.36, d * 0.28, pal.accent);
            fill_dot(p, w * 0.10, h * 0.16, w * 0.13, pal.accent2);
            fill_rect(p, w * 0.10, h * 0.44, 4.0, h * 0.44, pal.accent);
            fill_rect(p, w * 0.08, h * 0.90, w * 0.30, 3.0, pal.accent2);
        }
        // 2 · Mosaic: a pixel grid opposite a knocked-out block.
        2 => {
            let cell = w * 0.088;
            let step = cell + w * 0.034;
            let start_x = w * 0.42;
            let start_y = h * 0.24;
            for row in 0..4 {
                for col in 0..5 {
                    if rng.next().is_multiple_of(5) {
                        continue;
                    }
                    let color = match rng.next() % 3 {
                        0 => pal.accent,
                        1 => pal.accent2,
                        _ => pal.band,
                    };
                    fill_rect(
                        p,
                        start_x + col as f32 * step,
                        start_y + row as f32 * step,
                        cell,
                        cell,
                        color,
                    );
                }
            }
            let bx = w * 0.08;
            let by = h * 0.34;
            let bw = w * 0.24;
            let bh = h * 0.40;
            fill_rect(p, bx, by, bw, bh, pal.accent2);
            fill_rect(
                p,
                bx + bw * 0.28,
                by + bh * 0.28,
                bw * 0.44,
                bw * 0.44,
                pal.field,
            );
            fill_rect(p, w * 0.08, h * 0.16, w * 0.22, 3.0, pal.accent);
            fill_rect(p, w * 0.08, h * 0.86, w * 0.14, h * 0.14, pal.band);
        }
        // 3 · Staircase rising to the right under a small ringed sun.
        3 => {
            let unit = h * 0.17;
            fill_dot(p, w * 0.10, h * 0.14, w * 0.28, pal.accent2);
            fill_dot(
                p,
                w * 0.10 + w * 0.085,
                h * 0.14 + w * 0.085,
                w * 0.11,
                pal.field,
            );
            fill_rect(p, 0.0, h - unit, w * 0.24, unit, pal.accent);
            fill_rect(
                p,
                w * 0.24,
                h - unit * 1.8,
                w * 0.24,
                unit * 1.8,
                pal.accent2,
            );
            fill_rect(
                p,
                w * 0.48,
                h - unit * 2.7,
                w * 0.24,
                unit * 2.7,
                pal.accent,
            );
            fill_rect(
                p,
                w * 0.72,
                h - unit * 3.7,
                w * 0.28,
                unit * 3.7,
                pal.accent2,
            );
            fill_rect(p, w * 0.08, h * 0.56, w * 0.24, 3.0, pal.accent2);
        }
        // 4 · Monogram: one oversized initial, bled off the right edge.
        4 => {
            let initial: String = display
                .chars()
                .find(|ch| ch.is_alphanumeric())
                .unwrap_or('M')
                .to_string();
            let big = if serif { h * 1.06 } else { h * 0.80 }.max(96.0);
            let font = if serif {
                Font::new(SERIF, big).italic()
            } else {
                Font::new(FontKind::Ui, big).bold()
            };
            let gw = p.measure(font, &initial);
            let gx = w * 0.97 - gw;
            let gy = if serif { -h * 0.18 } else { -h * 0.14 };
            p.text(font, (gx, gy), &initial, Color::hex(pal.accent));
            fill_rect(p, w * 0.08, h * 0.68, w * 0.30, 3.0, pal.accent2);
            fill_rect(p, w * 0.08, h * 0.76, w * 0.11, w * 0.11, pal.accent2);
            fill_rect(p, w * 0.14, h * 0.18, 4.0, h * 0.22, pal.accent2);
            fill_dot(p, w * 0.86, h * 0.82, w * 0.09, pal.accent2);
        }
        // 5 · Pillars: three upright bars, like a cartridge's sound strip.
        _ => {
            let bw = w * 0.095;
            let bars: [(f32, f32, u32); 3] = [
                (w * 0.56, h * 0.44, pal.accent),
                (w * 0.70, h * 0.70, pal.accent2),
                (w * 0.84, h * 0.32, pal.accent),
            ];
            for (x, bh, color) in bars {
                p.rounded(Rect::new(x, h - bh, bw, bh), 5.0, Color::hex(color));
            }
            fill_dot(p, w * 0.09, h * 0.14, w * 0.30, pal.accent2);
            fill_dot(
                p,
                w * 0.09 + w * 0.075,
                h * 0.14 + w * 0.075,
                w * 0.15,
                pal.field,
            );
            fill_rect(p, w * 0.09, h * 0.60, w * 0.34, 4.0, pal.accent);
            fill_rect(p, w * 0.09, h * 0.68, w * 0.22, 4.0, pal.accent2);
            fill_rect(p, w * 0.09, h * 0.76, w * 0.12, 4.0, pal.accent);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    use cpui::{Context, Offscreen};

    use crate::app::AppOptions;
    use crate::library::Platform;
    use crate::player::Shared;
    use crate::settings::{Settings, ThemeMode};

    fn game(title: &str, platform: Platform, size: u64, code: Option<&str>) -> GameInfo {
        let ext = match platform {
            Platform::Gba => "gba",
            Platform::Gbc => "gbc",
            _ => "gb",
        };
        GameInfo {
            path: PathBuf::from(format!("C:/Games/{title}.{ext}")),
            title: title.to_string(),
            platform,
            size,
            game_code: code.map(str::to_string),
        }
    }

    fn test_app(mode: ThemeMode, games: Vec<GameInfo>) -> App {
        let mut app = App::with_shared(
            Settings {
                theme: mode,
                ..Settings::default()
            },
            AppOptions {
                audio_enabled: false,
                ..AppOptions::default()
            },
            Arc::new(Shared::new()),
        );
        app.page = Page::Library;
        app.library = games;
        app
    }

    fn sample_games() -> Vec<GameInfo> {
        vec![
            game(
                "POKEMON EMER",
                Platform::Gba,
                16 * 1024 * 1024,
                Some("BPEE"),
            ),
            game("KORO", Platform::Gb, 32 * 1024, None),
            game("ZELDA", Platform::Gba, 8 * 1024 * 1024, Some("AZLE")),
            game("TETRIS", Platform::Gb, 32 * 1024, None),
            game("BALATRO", Platform::Gbc, 1024 * 1024, Some("BALT")),
            game("Super Mario Land", Platform::Gb, 64 * 1024, None),
            game("FIRE RED", Platform::Gba, 16 * 1024 * 1024, Some("BPRE")),
            game("METROID", Platform::Gba, 8 * 1024 * 1024, Some("AMTE")),
            game("Link's Awakening", Platform::Gbc, 1024 * 1024, None),
            game("DONKEY KONG", Platform::Gb, 32 * 1024, None),
            game(
                "WarioWare, Inc.",
                Platform::Gba,
                8 * 1024 * 1024,
                Some("AZWE"),
            ),
        ]
    }

    #[test]
    fn shelf_layout_fits_common_windows() {
        for (w, h) in [
            (480.0, 320.0),
            (640.0, 480.0),
            (800.0, 600.0),
            (1280.0, 720.0),
            (1920.0, 1080.0),
        ] {
            let layout = ShelfLayout::for_window(w, h);
            assert!(
                layout.cols >= 2 && layout.cols <= 7,
                "{w}x{h}: cols {}",
                layout.cols
            );
            assert!(layout.card_w > 0.0, "{w}x{h}: card_w {}", layout.card_w);
            assert!(layout.cover_w > 0.0 && layout.cover_h > 0.0, "{w}x{h}");
            assert!(
                layout.card_h > layout.cover_h,
                "{w}x{h}: card_h {}",
                layout.card_h
            );
            assert!(layout.row_h > layout.card_h, "{w}x{h}");
            let used = layout.cols as f32 * layout.card_w + (layout.cols as f32 - 1.0) * layout.gap;
            assert!(
                used <= w - 2.0 * layout.pad + 0.01,
                "{w}x{h}: cards use {used} px, more than the content width"
            );
        }
    }

    #[test]
    fn filter_matches_title_filename_platform_and_code() {
        let games = sample_games();
        let all = filter_games(&games, "");
        assert_eq!(all, (0..games.len()).collect::<Vec<_>>());
        assert_eq!(filter_games(&games, "   "), all);
        assert_eq!(filter_games(&games, "zelda"), vec![2]);
        assert_eq!(filter_games(&games, "BALATRO.GBC"), vec![4]);
        assert_eq!(filter_games(&games, "BPEE"), vec![0]);
        // "Game Boy Advance" matches only GBA titles; "game boy" also matches GBC/SGB.
        assert_eq!(filter_games(&games, "advance"), vec![0, 2, 6, 7, 10]);
        assert!(filter_games(&games, "no-such-title").is_empty());
    }

    #[test]
    fn cover_specs_are_short_stable_and_varied() {
        let games = sample_games();
        for (index, game) in games.iter().enumerate() {
            let spec = CoverSpec::for_game(game, index);
            assert!(!spec.display.is_empty());
            assert!(spec.display.chars().count() <= 11, "{}", spec.display);
            assert_eq!(spec.palette, (hash_game(game) % 8) as usize);
            assert_eq!(
                spec.corner,
                game.game_code
                    .clone()
                    .unwrap_or_else(|| format!("NO. {:02}", index + 1))
            );
        }
        assert_eq!(display_title("koro"), "KORO");
        assert_eq!(display_title("Pokemon Emerald"), "POKEMON EMERALD");
        assert_eq!(display_title("  Zelda  "), "ZELDA");
        assert_eq!(cover_label("koro"), "KORO");
        assert_eq!(cover_label("Pokemon FireRed"), "Fire");
        assert_eq!(cover_label("BALATRO"), "Balatro");
        assert_eq!(cover_label("POKEMON EMER"), "Emer");
        assert!(uses_serif("Metroid"));
        assert!(!uses_serif("金庸群侠传"));
        // Hash depends on title and path, so identical titles in different folders differ.
        let a = game("SAME", Platform::Gb, 1, None);
        let mut b = a.clone();
        b.path = PathBuf::from("C:/Other/SAME.gb");
        assert_ne!(hash_game(&a), hash_game(&b));
    }

    #[test]
    fn grid_and_empty_states_render_at_several_sizes() {
        let (fonts, _) = crate::fonts::font_set();
        for (mode, games, w, h) in [
            (ThemeMode::Dark, sample_games(), 1280u32, 720u32),
            (ThemeMode::Light, sample_games(), 1280u32, 720u32),
            (ThemeMode::Dark, Vec::new(), 1280u32, 720u32),
            (ThemeMode::Dark, sample_games(), 480u32, 320u32),
            (ThemeMode::Dark, Vec::new(), 480u32, 320u32),
        ] {
            let mut app = test_app(mode, games);
            let mut target = Offscreen::with_fonts(w as f32, h as f32, 1.0, &fonts)
                .expect("create offscreen target");
            let mut ctx = Context::new(app.theme);
            let mut drawn = false;
            for _ in 0..4 {
                let out = ctx.frame(&mut target, &mut app);
                drawn = out.drawn;
            }
            assert!(drawn, "{w}x{h} {mode:?} did not draw");
            let snapshot = target.snapshot();
            assert_eq!((snapshot.width, snapshot.height), (w, h));
        }
    }
}
