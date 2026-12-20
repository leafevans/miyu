// SPDX-License-Identifier: MPL-2.0
//! Home: the Pocket Library landing page for the CPUI desktop frontend.
//!
//! The latest played game becomes a full-bleed poster (the original KORO sunset art for
//! KORO, a deterministic flat-colour typographic poster for every other title) with one
//! clear Resume action. When nothing has been played yet the same poster is the first-run
//! invitation. A quiet shelf on the right lists up to three recent games (filled up from
//! the library when there are fewer), and the top bar carries the Home / Library / Settings
//! navigation, theme and language quick toggles and the native CPUI Open-ROM dialog.
//!
//! Assets: KORO art is embedded from `desktop/assets/art/koro_scene_8x.png`; the
//! editorial serif stack comes from `fonts::font_set()` (Instrument Serif when the
//! `embedded-fonts` feature is on, Georgia otherwise).

use std::path::PathBuf;
use std::sync::OnceLock;
use std::time::Instant;

use cpui::{
    Bitmap, Color, ColorStop, CursorIcon, FileDialog, FileDialogOutcome, Font, FontKind,
    FontWeight, GradientShape, IconName, Painter, Place, Rect, Shortcut, Style, Theme, Ui,
};

use crate::app::{App, Page, ToastKind};
use crate::i18n::{self, Lang, Language};
use crate::library::{GameInfo, Platform, format_size};
use crate::settings::RecentEntry;

/// Warm cream used for copy over the poster.
const HERO_CREAM: u32 = 0xFBF4E5;
/// Burnt orange from the Pocket Library accent pair, for dots and the resume chevron.
const HERO_ORANGE: u32 = 0xFF7A4B;
/// Height of the Home top bar including its hairline.
const TOPBAR_HEIGHT: f32 = 64.0;
/// Height of the quiet key-hint footer including its hairline.
const FOOTER_HEIGHT: f32 = 42.0;
/// File-dialog key for Add a folder (the ROM picker uses `App::open_rom_dialog`).
const FOLDER_DIALOG_KEY: &str = "miyu-home-add-folder";
/// Original Miyu KORO poster art, pre-upscaled 8x (1280x1152, 10:9 like the GBC frame).
const KORO_SCENE_PNG: &[u8] = include_bytes!("../../assets/art/koro_scene_8x.png");

/// Decoded KORO poster, decoded once for the lifetime of the process.
fn koro_scene() -> Option<&'static Bitmap> {
    static KORO: OnceLock<Option<Bitmap>> = OnceLock::new();
    KORO.get_or_init(|| Bitmap::from_png(KORO_SCENE_PNG).ok())
        .as_ref()
}

/// The editorial display face registered as stack 0 by [`crate::fonts::font_set`].
fn serif_kind() -> FontKind {
    static SERIF: OnceLock<FontKind> = OnceLock::new();
    *SERIF.get_or_init(|| crate::fonts::font_set().1.serif)
}

fn hash_text(text: &str) -> u64 {
    // FNV-1a: deterministic across runs, so a game's cover never changes colour.
    let mut hash = 0xcbf2_9ce4_8422_2325u64;
    for byte in text.as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

#[derive(Clone, Copy)]
struct PosterPalette {
    bg: u32,
    shape: u32,
    accent: u32,
    dark: u32,
    text: u32,
}

fn poster_palette(title: &str) -> PosterPalette {
    let upper = title.to_ascii_uppercase();
    let idx = if upper.contains("KORO") {
        0
    } else if upper.contains("BALATRO") {
        1
    } else if upper.contains("POK") || upper.contains("FIRE") {
        2
    } else {
        (hash_text(title) % 6) as usize
    };
    match idx {
        0 => PosterPalette {
            bg: 0xE95829,
            shape: 0xFFE4AF,
            accent: 0xF7B36A,
            dark: 0x17122E,
            text: 0xFBF2DF,
        },
        1 => PosterPalette {
            bg: 0x5A1626,
            shape: 0x7E2034,
            accent: 0xC63A2E,
            dark: 0x300B16,
            text: 0xFBF2DF,
        },
        2 => PosterPalette {
            bg: 0x1D2A78,
            shape: 0xE95829,
            accent: 0xFFB463,
            dark: 0x121A53,
            text: 0xFFF1D0,
        },
        3 => PosterPalette {
            bg: 0x254E3B,
            shape: 0xE7E1A4,
            accent: 0x7FB89A,
            dark: 0x0F271D,
            text: 0xFBF2DF,
        },
        // Light paper cover: cream label stays legible over the bottom ink shade.
        4 => PosterPalette {
            bg: 0xE7D7B8,
            shape: 0x1D2A78,
            accent: 0xE95829,
            dark: 0x1A1613,
            text: 0xFBF2DF,
        },
        _ => PosterPalette {
            bg: 0x3A2B57,
            shape: 0xF3A86B,
            accent: 0xF6E6C6,
            dark: 0x181124,
            text: 0xFBF2DF,
        },
    }
}

fn is_koro(title: &str) -> bool {
    title.to_ascii_uppercase().contains("KORO")
}

/// ROM headers and file stems sometimes arrive as lowercase slugs. Present them as
/// shelf titles rather than raw filenames.
fn display_title(title: &str) -> String {
    let trimmed = title.trim();
    if trimmed.is_ascii() {
        let head = trimmed.split('-').next().unwrap_or(trimmed).trim();
        if trimmed.chars().any(|c| c.is_ascii_lowercase()) || trimmed.contains('-') {
            return head.to_uppercase();
        }
    }
    trimmed.to_string()
}

/// Short label for the typographic cover plate; the full title stays in the row beside
/// it, so the plate never has to truncate mid-word.
fn cover_label(title: &str) -> String {
    let upper = title.to_ascii_uppercase();
    if upper.contains("KORO") {
        "KORO".to_string()
    } else if upper.contains("BALATRO") {
        "Balatro".to_string()
    } else if upper.contains("POK") || upper.contains("FIRE") {
        "Fire".to_string()
    } else {
        let display = display_title(title);
        if display.is_ascii() {
            let mut chars = display.chars();
            match chars.next() {
                Some(first) => {
                    first.to_uppercase().collect::<String>() + &chars.as_str().to_lowercase()
                }
                None => display,
            }
        } else {
            display
        }
    }
}

/// One row of the right-hand shelf.
#[derive(Clone, Debug, PartialEq, Eq)]
struct ShelfItem {
    path: PathBuf,
    title: String,
    platform: Platform,
    meta: String,
}

/// Recent games first (up to three), then the rest of the library alphabetically.
fn shelf_items(
    recent: &[RecentEntry],
    library: &[GameInfo],
    lang: Lang,
    now: u64,
) -> Vec<ShelfItem> {
    let mut items = Vec::new();
    let mut used: Vec<PathBuf> = Vec::new();
    for entry in recent.iter().take(3) {
        used.push(entry.path.clone());
        items.push(ShelfItem {
            path: entry.path.clone(),
            title: entry.title.clone(),
            platform: entry.platform,
            meta: i18n::relative_time(lang, now.saturating_sub(entry.last_played)),
        });
    }
    if items.len() < 3 {
        let mut rest: Vec<&GameInfo> = library
            .iter()
            .filter(|game| !used.contains(&game.path))
            .collect();
        rest.sort_by_key(|game| game.title.to_lowercase());
        for game in rest.into_iter().take(3 - items.len()) {
            items.push(ShelfItem {
                path: game.path.clone(),
                title: game.title.clone(),
                platform: game.platform,
                meta: format_size(game.size),
            });
        }
    }
    items
}

/// Responsive geometry of the Home page. Sizes are logical pixels; the wide layout
/// keeps the poster at the console's 10:9 shape beside the shelf, the compact layout
/// stacks them inside a scroll area.
#[derive(Clone, Copy, Debug, PartialEq)]
struct HomeLayout {
    /// Stack poster above shelf instead of side by side.
    compact: bool,
    /// The page scrolls (compact, or a window too short for the two-column shape).
    scroll: bool,
    pad_x: f32,
    gap: f32,
    hero_w: f32,
    hero_h: f32,
    shelf_w: f32,
}

fn home_layout(vp_w: f32, vp_h: f32) -> HomeLayout {
    let vp_w = vp_w.max(320.0);
    let vp_h = vp_h.max(320.0);
    let compact = vp_w < 900.0;
    if compact {
        let pad_x = if vp_w < 620.0 { 18.0 } else { 28.0 };
        let inner_w = (vp_w - 2.0 * pad_x).max(240.0);
        let hero_w = inner_w.min(760.0);
        HomeLayout {
            compact: true,
            scroll: true,
            pad_x,
            gap: 22.0,
            hero_w,
            hero_h: hero_w * 0.9,
            shelf_w: inner_w,
        }
    } else {
        let pad_x = if vp_w < 1160.0 { 28.0 } else { 40.0 };
        let inner_w = (vp_w - 2.0 * pad_x).max(600.0);
        let gap = if inner_w < 1000.0 {
            26.0
        } else if inner_w < 1300.0 {
            34.0
        } else {
            38.0
        };
        let top = 16.0;
        let bottom = 16.0;
        let avail_h = (vp_h - TOPBAR_HEIGHT - FOOTER_HEIGHT - top - bottom).max(180.0);
        let shelf_min = 300.0;
        let max_hero_w = (inner_w - gap - shelf_min).max(340.0);
        let hero_h = avail_h.min(760.0).min(max_hero_w * 0.9).max(220.0);
        let hero_w = hero_h / 0.9;
        let shelf_w = (inner_w - gap - hero_w).max(280.0);
        HomeLayout {
            compact: false,
            scroll: vp_h < 430.0,
            pad_x,
            gap,
            hero_w,
            hero_h,
            shelf_w,
        }
    }
}

/// Actions collected while drawing. They are applied after the tree is built so app
/// state (page, settings, dialog) is never mutated in the middle of a declaration.
#[derive(Default)]
struct HomeAction {
    nav: Option<Page>,
    open_rom: bool,
    add_folder: bool,
    open_path: Option<PathBuf>,
    toggle_theme: bool,
    cycle_language: bool,
}

fn next_language(current: Language) -> Language {
    let all = Language::ALL;
    let index = all
        .iter()
        .position(|&language| language == current)
        .unwrap_or(0);
    all[(index + 1) % all.len()]
}

fn hairline(ui: &mut Ui<'_>, color: Color) {
    ui.container(Style::row().w_fill().h(1.0).bg(color))
        .children(|_| {});
}

fn nav_button(
    ui: &mut Ui<'_>,
    t: &Theme,
    label: &'static str,
    icon: IconName,
    active: bool,
) -> bool {
    let fg = if active { t.accent } else { t.muted_foreground };
    let base_bg = if active {
        t.accent.alpha(0.15)
    } else {
        Color::hex(0x000000).alpha(0.0)
    };
    let hover_bg = if active {
        t.accent.alpha(0.22)
    } else {
        t.muted
    };
    let (_, resp) = ui
        .row()
        .h(34.0)
        .px(11.0)
        .gap(6.0)
        .rounded(10.0)
        .items_center()
        .bg(base_bg)
        .hover(move |s| s.bg(hover_bg))
        .active(|s| s.opacity(0.82))
        .children_with_response(|ui| {
            ui.icon(icon).size(15.0).text_color(fg);
            ui.text(label)
                .text_size(12.5)
                .line_height(16.0)
                .font_weight(if active {
                    FontWeight::SEMIBOLD
                } else {
                    FontWeight::MEDIUM
                })
                .text_color(fg);
        });
    if resp.hovered() {
        ui.set_cursor(CursorIcon::Pointer);
    }
    resp.clicked()
}

fn top_bar(ui: &mut Ui<'_>, app: &App, action: &mut HomeAction, layout: &HomeLayout, narrow: bool) {
    let t = app.theme;
    let lang = app.lang;
    let page = app.page;
    let dark = t.is_dark();
    let language_label = app.settings.language.label(lang);
    let theme_icon = if dark { IconName::Sun } else { IconName::Moon };
    let theme_tip = format!(
        "{} · {}",
        lang.t("Theme"),
        if dark {
            lang.t("Dark")
        } else {
            lang.t("Light")
        }
    );
    let brand = |ui: &mut Ui<'_>| {
        ui.row().items_center().gap(8.0).children(|ui| {
            ui.icon(IconName::Sparkle).size(20.0).text_color(t.accent);
            ui.text("MIYU")
                .font(serif_kind())
                .italic()
                .text_size(26.0)
                .line_height(28.0)
                .text_color(t.foreground);
            if !narrow {
                ui.text("POCKET LIBRARY")
                    .mono()
                    .text_size(9.5)
                    .line_height(12.0)
                    .letter_spacing(1.1)
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(t.muted_foreground);
            }
        });
    };

    if narrow {
        ui.column().w_fill().children(|ui| {
            ui.row()
                .w_fill()
                .h(54.0)
                .px(layout.pad_x)
                .items_center()
                .gap(8.0)
                .children(|ui| {
                    brand(ui);
                    ui.spacer();
                    if ui
                        .button(lang.t("Theme"))
                        .icon(theme_icon)
                        .outline()
                        .small()
                        .icon_only()
                        .tooltip(theme_tip.clone())
                        .clicked()
                    {
                        action.toggle_theme = true;
                    }
                    if ui
                        .button(language_label)
                        .icon(IconName::Globe)
                        .outline()
                        .small()
                        .icon_only()
                        .tooltip(lang.t("Language"))
                        .clicked()
                    {
                        action.cycle_language = true;
                    }
                    if ui
                        .button(lang.t("Open ROM"))
                        .icon(IconName::FolderOpen)
                        .primary()
                        .small()
                        .clicked()
                    {
                        action.open_rom = true;
                    }
                });
            ui.row()
                .w_fill()
                .px(layout.pad_x)
                .pb(8.0)
                .gap(4.0)
                .items_center()
                .children(|ui| {
                    if nav_button(ui, &t, lang.t("Home"), IconName::Home, page == Page::Home) {
                        action.nav = Some(Page::Home);
                    }
                    if nav_button(
                        ui,
                        &t,
                        lang.t("Library"),
                        IconName::Folders,
                        page == Page::Library,
                    ) {
                        action.nav = Some(Page::Library);
                    }
                    if nav_button(
                        ui,
                        &t,
                        lang.t("Settings"),
                        IconName::Settings,
                        page == Page::Settings,
                    ) {
                        action.nav = Some(Page::Settings);
                    }
                });
            hairline(ui, t.border);
        });
    } else {
        ui.column().w_fill().children(|ui| {
            ui.row()
                .w_fill()
                .h(63.0)
                .px(layout.pad_x)
                .items_center()
                .gap(10.0)
                .children(|ui| {
                    brand(ui);
                    ui.container(Style::row().w(1.0).h(20.0).bg(t.border))
                        .children(|_| {});
                    if nav_button(ui, &t, lang.t("Home"), IconName::Home, page == Page::Home) {
                        action.nav = Some(Page::Home);
                    }
                    if nav_button(
                        ui,
                        &t,
                        lang.t("Library"),
                        IconName::Folders,
                        page == Page::Library,
                    ) {
                        action.nav = Some(Page::Library);
                    }
                    if nav_button(
                        ui,
                        &t,
                        lang.t("Settings"),
                        IconName::Settings,
                        page == Page::Settings,
                    ) {
                        action.nav = Some(Page::Settings);
                    }
                    ui.spacer();
                    if ui
                        .button(lang.t("Theme"))
                        .icon(theme_icon)
                        .outline()
                        .icon_only()
                        .tooltip(theme_tip)
                        .clicked()
                    {
                        action.toggle_theme = true;
                    }
                    if ui
                        .button(language_label)
                        .icon(IconName::Globe)
                        .outline()
                        .tooltip(lang.t("Language"))
                        .clicked()
                    {
                        action.cycle_language = true;
                    }
                    if ui
                        .button(lang.t("Open ROM"))
                        .icon(IconName::FolderOpen)
                        .primary()
                        .large()
                        .clicked()
                    {
                        action.open_rom = true;
                    }
                });
            hairline(ui, t.border);
        });
    }
}

fn primary_action(ui: &mut Ui<'_>, label: &str) -> bool {
    let cream = Color::hex(HERO_CREAM);
    let (_, resp) = ui
        .row()
        .h(46.0)
        .pl(18.0)
        .pr(12.0)
        .gap(11.0)
        .rounded_full()
        .bg(cream)
        .shadow(22.0, 10.0, Color::hex(0x000000).alpha(0.38))
        .items_center()
        .hover(|s| s.bg(Color::hex(0xFFFFFF)))
        .active(|s| s.opacity(0.86))
        .children_with_response(|ui| {
            ui.text(label.to_string())
                .text_size(13.5)
                .line_height(16.0)
                .font_weight(FontWeight::BOLD)
                .text_color(Color::hex(0x1A1511));
            ui.row()
                .size(25.0, 25.0)
                .rounded_full()
                .bg(Color::hex(HERO_ORANGE))
                .items_center()
                .justify_center()
                .children(|ui| {
                    ui.icon(IconName::ChevronRight)
                        .size(13.0)
                        .text_color(Color::hex(0x1A0D08));
                });
        });
    if resp.hovered() {
        ui.set_cursor(CursorIcon::Pointer);
    }
    resp.clicked()
}

fn secondary_action(ui: &mut Ui<'_>, label: &str, icon: IconName) -> bool {
    let cream = Color::hex(HERO_CREAM);
    let (_, resp) = ui
        .row()
        .h(46.0)
        .px(16.0)
        .gap(7.0)
        .rounded_full()
        .border(1.0, cream.alpha(0.28))
        .bg(Color::hex(0x0B091C).alpha(0.40))
        .items_center()
        .hover(|s| s.bg(Color::hex(0x0B091C).alpha(0.72)))
        .active(|s| s.opacity(0.84))
        .children_with_response(|ui| {
            ui.icon(icon).size(15.0).text_color(cream);
            ui.text(label.to_string())
                .text_size(13.0)
                .line_height(16.0)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(cream);
        });
    if resp.hovered() {
        ui.set_cursor(CursorIcon::Pointer);
    }
    resp.clicked()
}

fn hero_poster(
    ui: &mut Ui<'_>,
    app: &App,
    featured: &Option<RecentEntry>,
    layout: &HomeLayout,
    action: &mut HomeAction,
    now_secs: u64,
) {
    let lang = app.lang;
    let w = layout.hero_w;
    let h = layout.hero_h;
    let hero_pad = (w * 0.047).clamp(22.0, 40.0);
    let usable_title_w = (w - 2.0 * hero_pad).max(120.0);
    let use_scene = featured.as_ref().is_none_or(|entry| is_koro(&entry.title));
    let (kicker, hero_title, meta_platform, meta_text) = match featured {
        Some(entry) => (
            format!("{} · SAVE 01", lang.t("Continue playing")),
            display_title(&entry.title),
            Some(entry.platform),
            Some(i18n::relative_time(
                lang,
                now_secs.saturating_sub(entry.last_played),
            )),
        ),
        None => (
            lang.t("NEW SESSION").to_string(),
            "Miyu".to_string(),
            None,
            Some(lang.t("Choose a ROM and press start").to_string()),
        ),
    };
    let hero_ascii = featured.is_none() || hero_title.is_ascii();
    let base_title_size = (w * 0.195).clamp(72.0, 160.0);
    let title_chars = hero_title.chars().count().max(1) as f32;
    let title_size = if hero_ascii {
        base_title_size
            .min(usable_title_w / (title_chars * 0.54))
            .max(44.0)
    } else {
        (base_title_size * 0.58)
            .min(usable_title_w / title_chars)
            .max(34.0)
    };
    let title_mt = (h * 0.035).clamp(10.0, 24.0);
    let meta_mt = (h * 0.035).clamp(12.0, 24.0);

    ui.stack()
        .size(w, h)
        .rounded(22.0)
        .overflow_hidden()
        .bg(Color::hex(0x141127))
        .shadow(44.0, 26.0, Color::hex(0x000000).alpha(0.42))
        .children(|ui| {
            if use_scene {
                match koro_scene() {
                    Some(bitmap) => {
                        ui.image(bitmap).size(w, h);
                    }
                    None => {
                        ui.canvas(w, h).paint(|p| paint_hero_art(p, "", w, h));
                    }
                }
            } else {
                let title = featured
                    .as_ref()
                    .map(|entry| entry.title.clone())
                    .unwrap_or_default();
                ui.canvas(w, h).paint(|p| paint_hero_art(p, &title, w, h));
            }
            ui.canvas(w, h).paint(|p| paint_hero_shades(p, w, h));
            // Copy block: kicker/title/meta at the top, primary action at the bottom.
            ui.column()
                .absolute()
                .inset(0.0)
                .justify_between()
                .items_start()
                .px(hero_pad)
                .pt((hero_pad * 0.9).max(22.0))
                .pb((hero_pad * 0.85).max(22.0))
                .children(|ui| {
                    ui.column()
                        .items_start()
                        .max_w(usable_title_w)
                        .children(|ui| {
                            ui.row().items_center().gap(8.0).children(|ui| {
                                ui.row()
                                    .size(6.0, 6.0)
                                    .rounded_full()
                                    .bg(Color::hex(HERO_ORANGE))
                                    .children(|_| {});
                                ui.text(kicker)
                                    .text_size(12.0)
                                    .line_height(15.0)
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(Color::hex(HERO_CREAM));
                            });
                            ui.container(Style::row().w(usable_title_w).mt(title_mt))
                                .children(|ui| {
                                    let title = ui
                                        .text(hero_title)
                                        .truncate()
                                        .w_fill()
                                        .text_color(Color::hex(HERO_CREAM));
                                    if hero_ascii {
                                        title
                                            .font(serif_kind())
                                            .italic()
                                            .font_weight(FontWeight::NORMAL)
                                            .text_size(title_size)
                                            .line_height(title_size * 0.98);
                                    } else {
                                        title
                                            .font_weight(FontWeight::BOLD)
                                            .text_size(title_size)
                                            .line_height(title_size * 1.15);
                                    }
                                });
                            ui.row().mt(meta_mt).items_center().gap(9.0).children(|ui| {
                                ui.row()
                                    .size(5.0, 5.0)
                                    .rounded_full()
                                    .bg(Color::hex(HERO_ORANGE))
                                    .children(|_| {});
                                if let Some(platform) = meta_platform {
                                    ui.row()
                                        .h(21.0)
                                        .px(6.0)
                                        .rounded(4.0)
                                        .border(1.0, Color::hex(HERO_CREAM).alpha(0.36))
                                        .bg(Color::hex(0x100C22).alpha(0.25))
                                        .items_center()
                                        .children(|ui| {
                                            ui.text(platform.short())
                                                .mono()
                                                .text_size(8.5)
                                                .line_height(10.0)
                                                .font_weight(FontWeight::SEMIBOLD)
                                                .text_color(Color::hex(0xFFE8BA));
                                        });
                                    ui.text(platform.long().to_uppercase())
                                        .mono()
                                        .text_size(10.0)
                                        .line_height(12.0)
                                        .font_weight(FontWeight::MEDIUM)
                                        .letter_spacing(0.6)
                                        .text_color(Color::hex(HERO_CREAM).alpha(0.60));
                                }
                                if let Some(text) = meta_text {
                                    ui.text(text)
                                        .text_size(11.5)
                                        .line_height(15.0)
                                        .text_color(Color::hex(HERO_CREAM).alpha(0.78));
                                }
                            });
                        });
                    ui.row().items_center().gap(10.0).children(|ui| {
                        let label = if featured.is_some() {
                            lang.t("Resume")
                        } else {
                            lang.t("Open ROM")
                        };
                        if primary_action(ui, label) {
                            if let Some(entry) = featured {
                                action.open_path = Some(entry.path.clone());
                            } else {
                                action.open_rom = true;
                            }
                        }
                        if featured.is_none()
                            && secondary_action(ui, lang.t("Add a folder"), IconName::Folder)
                        {
                            action.add_folder = true;
                        }
                    });
                });
        });
}

#[allow(clippy::too_many_arguments)]
fn shelf_row(
    ui: &mut Ui<'_>,
    t: &Theme,
    lang: Lang,
    item: &ShelfItem,
    index: usize,
    shelf_w: f32,
    row_h: f32,
    cover_w: f32,
    cover_h: f32,
    row_title: f32,
    show_platform_long: bool,
    action: &mut HomeAction,
) {
    let _ = lang;
    let shown_title = display_title(&item.title);
    let title_ascii = shown_title.is_ascii();
    let play_size = if shelf_w < 340.0 { 28.0 } else { 32.0 };
    let gap = if shelf_w < 360.0 { 11.0 } else { 15.0 };
    let hover_bg = t.muted.alpha(0.55);
    let (_, resp) = ui
        .row()
        .w_fill()
        .h(row_h)
        .px(10.0)
        .gap(gap)
        .items_center()
        .bg(Color::hex(0x000000).alpha(0.0))
        .hover(move |s| s.bg(hover_bg))
        .active(|s| s.opacity(0.86))
        .children_with_response(|ui| {
            ui.stack()
                .size(cover_w, cover_h)
                .rounded(10.0)
                .overflow_hidden()
                .shadow(18.0, 10.0, Color::hex(0x000000).alpha(0.32))
                .children(|ui| {
                    ui.canvas(cover_w, cover_h)
                        .paint(|p| paint_cover_plate(p, &item.title, cover_w, cover_h, index));
                });
            ui.column().w_fill().min_w(0.0).gap(0.0).children(|ui| {
                let name = ui
                    .text(shown_title)
                    .truncate()
                    .w_fill()
                    .text_color(t.foreground);
                if title_ascii {
                    name.font(serif_kind())
                        .font_weight(FontWeight::NORMAL)
                        .text_size(row_title)
                        .line_height(row_title * 1.04);
                } else {
                    name.font_weight(FontWeight::BOLD)
                        .text_size(row_title * 0.68)
                        .line_height(row_title * 0.68 * 1.16);
                }
                ui.row()
                    .mt(8.0)
                    .gap(7.0)
                    .items_center()
                    .w_fill()
                    .children(|ui| {
                        ui.row()
                            .h(20.0)
                            .px(5.0)
                            .rounded(4.0)
                            .border(1.0, t.border_strong)
                            .items_center()
                            .children(|ui| {
                                ui.text(item.platform.short())
                                    .mono()
                                    .text_size(8.0)
                                    .line_height(10.0)
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .text_color(t.muted_foreground);
                            });
                        if show_platform_long {
                            ui.text(item.platform.long().to_uppercase())
                                .mono()
                                .text_size(8.0)
                                .line_height(10.0)
                                .letter_spacing(0.4)
                                .text_color(t.muted_foreground.alpha(0.75));
                        }
                        ui.row()
                            .size(3.0, 3.0)
                            .rounded_full()
                            .bg(t.muted_foreground.alpha(0.65))
                            .children(|_| {});
                        ui.text(item.meta.clone())
                            .mono()
                            .text_size(9.0)
                            .line_height(12.0)
                            .truncate()
                            .w_fill()
                            .text_color(t.muted_foreground);
                    });
            });
            ui.row()
                .size(play_size, play_size)
                .rounded_full()
                .border(1.0, t.border_strong)
                .items_center()
                .justify_center()
                .children(|ui| {
                    ui.icon(IconName::Play)
                        .size(if play_size < 30.0 { 11.0 } else { 12.0 })
                        .text_color(t.foreground);
                });
        });
    if resp.hovered() {
        ui.set_cursor(CursorIcon::Pointer);
    }
    if resp.clicked() {
        action.open_path = Some(item.path.clone());
    }
}

fn add_row(ui: &mut Ui<'_>, t: &Theme, lang: Lang, shelf_w: f32, action: &mut HomeAction) {
    hairline(ui, t.border);
    let hover_bg = t.muted.alpha(0.55);
    ui.row()
        .w_fill()
        .h(60.0)
        .px(10.0)
        .gap(8.0)
        .items_center()
        .children(|ui| {
            let (_, open) = ui
                .row()
                .w_fill()
                .h(46.0)
                .gap(11.0)
                .items_center()
                .rounded(9.0)
                .bg(Color::hex(0x000000).alpha(0.0))
                .hover(move |s| s.bg(hover_bg))
                .children_with_response(|ui| {
                    ui.row()
                        .size(31.0, 31.0)
                        .rounded_full()
                        .bg(t.accent)
                        .items_center()
                        .justify_center()
                        .children(|ui| {
                            ui.icon(IconName::Plus)
                                .size(14.0)
                                .text_color(t.accent_foreground);
                        });
                    ui.column().w_fill().min_w(0.0).gap(2.0).children(|ui| {
                        ui.text(lang.t("Open a ROM"))
                            .text_size(12.5)
                            .line_height(16.0)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(t.foreground);
                        ui.text(lang.t("Add a folder of ROMs to build your collection."))
                            .truncate()
                            .w_fill()
                            .text_size(10.5)
                            .line_height(14.0)
                            .text_color(t.muted_foreground);
                    });
                    if shelf_w >= 370.0 {
                        ui.row()
                            .h(20.0)
                            .px(6.0)
                            .rounded(5.0)
                            .border(1.0, t.border)
                            .bg(t.surface)
                            .items_center()
                            .children(|ui| {
                                ui.text("Ctrl O")
                                    .mono()
                                    .text_size(8.0)
                                    .line_height(10.0)
                                    .text_color(t.muted_foreground);
                            });
                    }
                });
            if open.hovered() {
                ui.set_cursor(CursorIcon::Pointer);
            }
            if open.clicked() {
                action.open_rom = true;
            }
            let (_, folder) = ui
                .row()
                .h(34.0)
                .px(7.0)
                .gap(3.0)
                .rounded(8.0)
                .items_center()
                .bg(Color::hex(0x000000).alpha(0.0))
                .hover(move |s| s.bg(hover_bg))
                .children_with_response(|ui| {
                    ui.text(lang.t("Add a folder"))
                        .text_size(10.5)
                        .line_height(13.0)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(t.muted_foreground);
                    ui.icon(IconName::ChevronRight)
                        .size(12.0)
                        .text_color(t.muted_foreground.alpha(0.7));
                });
            if folder.hovered() {
                ui.set_cursor(CursorIcon::Pointer);
            }
            if folder.clicked() {
                action.add_folder = true;
            }
        });
}

#[allow(clippy::too_many_arguments)]
fn shelf_panel(
    ui: &mut Ui<'_>,
    app: &App,
    items: &[ShelfItem],
    library_count: usize,
    layout: &HomeLayout,
    fixed_h: Option<f32>,
    action: &mut HomeAction,
) {
    let t = app.theme;
    let lang = app.lang;
    let shelf_w = layout.shelf_w;
    let row_title = if shelf_w < 360.0 {
        24.0
    } else if shelf_w < 460.0 {
        27.0
    } else {
        30.0
    };
    let row_count = items.len().max(1);
    let rows_budget = (fixed_h.unwrap_or(layout.hero_h) - 42.0 - 60.0).max(120.0);
    let row_h = if layout.compact {
        108.0
    } else {
        (rows_budget / row_count as f32).clamp(94.0, 148.0)
    };
    let cover_h = (row_h - 26.0).clamp(62.0, 108.0);
    let cover_w = (cover_h * 0.8).round();
    let show_platform_long = shelf_w >= 440.0;
    let count_text = format!("{:02}", library_count.max(items.len()));

    let mut col = ui.column().w(shelf_w).gap(0.0);
    if let Some(h) = fixed_h {
        col = col.h(h);
    }
    col.children(|ui| {
        ui.row()
            .w_fill()
            .h(42.0)
            .px(10.0)
            .items_center()
            .justify_between()
            .children(|ui| {
                ui.text(lang.t("Library"))
                    .text_size(20.0)
                    .line_height(24.0)
                    .font_weight(FontWeight::BOLD)
                    .text_color(t.foreground);
                let (_, link) = ui
                    .row()
                    .h(28.0)
                    .px(5.0)
                    .gap(5.0)
                    .rounded(7.0)
                    .items_center()
                    .bg(Color::hex(0x000000).alpha(0.0))
                    .hover(move |s| s.bg(t.muted))
                    .children_with_response(|ui| {
                        ui.text(count_text.clone())
                            .mono()
                            .text_size(9.0)
                            .line_height(12.0)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(t.foreground);
                        ui.text("GAMES")
                            .mono()
                            .text_size(8.5)
                            .line_height(11.0)
                            .text_color(t.muted_foreground);
                        ui.icon(IconName::ChevronRight)
                            .size(13.0)
                            .text_color(t.muted_foreground);
                    });
                if link.hovered() {
                    ui.set_cursor(CursorIcon::Pointer);
                }
                if link.clicked() {
                    action.nav = Some(Page::Library);
                }
            });
        hairline(ui, t.border);
        if items.is_empty() {
            if fixed_h.is_some() {
                ui.spacer();
            }
            ui.column().w_fill().px(10.0).py(18.0).gap(7.0).children(|ui| {
                ui.text(lang.t("Your recent games will appear here"))
                    .text_size(15.0)
                    .line_height(20.0)
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(t.foreground);
                ui.text(lang.t(
                    "Open a ROM to start your first session. Miyu remembers the last few games you played.",
                ))
                .text_size(12.0)
                .line_height(19.0)
                .text_color(t.muted_foreground);
            });
            if fixed_h.is_some() {
                ui.spacer();
            }
        } else {
            for (index, item) in items.iter().enumerate() {
                shelf_row(
                    ui,
                    &t,
                    lang,
                    item,
                    index,
                    shelf_w,
                    row_h,
                    cover_w,
                    cover_h,
                    row_title,
                    show_platform_long,
                    action,
                );
            }
            if fixed_h.is_some() {
                ui.spacer();
            }
        }
        add_row(ui, &t, lang, shelf_w, action);
    });
}

fn hero_hint(ui: &mut Ui<'_>, t: &Theme, key: &str, label: &str) {
    ui.row().items_center().gap(6.0).children(|ui| {
        ui.row()
            .h(19.0)
            .min_w(22.0)
            .px(5.0)
            .rounded(5.0)
            .border(1.0, t.border_strong)
            .bg(t.surface.alpha(0.5))
            .items_center()
            .justify_center()
            .children(|ui| {
                ui.text(key.to_string())
                    .mono()
                    .text_size(8.0)
                    .line_height(10.0)
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(t.muted_foreground);
            });
        ui.text(label.to_string())
            .text_size(10.5)
            .line_height(13.0)
            .text_color(t.muted_foreground);
    });
}

fn footer(ui: &mut Ui<'_>, t: &Theme, lang: Lang, vp_w: f32, core_ok: bool, pad_x: f32) {
    hairline(ui, t.border);
    ui.row()
        .w_fill()
        .h(FOOTER_HEIGHT - 1.0)
        .px(pad_x)
        .items_center()
        .justify_between()
        .children(|ui| {
            ui.row().items_center().gap(18.0).children(|ui| {
                hero_hint(ui, t, "Space", lang.t("Pause"));
                hero_hint(ui, t, "Tab", lang.t("Fast-forward"));
                if vp_w >= 1160.0 {
                    hero_hint(ui, t, "F5", lang.t("Save slot 1"));
                    hero_hint(ui, t, "F9", lang.t("Load slot 1"));
                }
            });
            if vp_w >= 620.0 {
                ui.row().items_center().gap(7.0).children(|ui| {
                    ui.row()
                        .size(5.0, 5.0)
                        .rounded_full()
                        .bg(if core_ok { t.success } else { t.warning })
                        .children(|_| {});
                    ui.text(format!("{} · ABI 1", lang.t("Core ready")))
                        .mono()
                        .text_size(8.5)
                        .line_height(11.0)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(t.muted_foreground.alpha(0.8));
                });
            }
        });
}

#[allow(clippy::too_many_arguments)]
fn body_content(
    ui: &mut Ui<'_>,
    app: &App,
    featured: &Option<RecentEntry>,
    items: &[ShelfItem],
    library_count: usize,
    layout: &HomeLayout,
    action: &mut HomeAction,
    now_secs: u64,
    scrolling: bool,
) {
    let mut body = ui.column().w_fill().px(layout.pad_x).pt(16.0).pb(16.0);
    if !scrolling {
        body = body.h_fill();
    }
    body.children(|ui| {
        if layout.compact {
            ui.column()
                .w_fill()
                .gap(layout.gap)
                .items_start()
                .children(|ui| {
                    hero_poster(ui, app, featured, layout, action, now_secs);
                    shelf_panel(ui, app, items, library_count, layout, None, action);
                });
        } else {
            ui.row()
                .w_fill()
                .items_start()
                .gap(layout.gap)
                .children(|ui| {
                    hero_poster(ui, app, featured, layout, action, now_secs);
                    shelf_panel(
                        ui,
                        app,
                        items,
                        library_count,
                        layout,
                        Some(layout.hero_h),
                        action,
                    );
                });
        }
    });
}

fn add_library_folder(app: &mut App, dir: PathBuf, now: Instant) {
    if !app.settings.library_dirs.contains(&dir) {
        app.settings.library_dirs.push(dir);
        let _ = app.settings.save();
    }
    let count = app.rescan_library();
    app.show_toast(
        i18n::library_folder_added(app.lang, count),
        ToastKind::Success,
        now,
    );
}

/// Paints the KORO-shaped sunset poster with flat-colour geometry and a large
/// typographic mark; used for every non-KORO title (and as the art fallback if the
/// embedded PNG cannot be decoded).
fn paint_hero_art(p: &mut Painter<'_>, title: &str, w: f32, h: f32) {
    let palette = poster_palette(title);
    let seed = hash_text(title);
    let variant = (seed % 3) as usize;
    let color = |hex: u32| Color::hex(hex);
    p.rect(Rect::new(0.0, 0.0, w, h), color(palette.bg));
    match variant {
        0 => {
            let d = h * 0.72;
            p.rounded(
                Rect::new(w - w * 0.08 - d, h * 0.08, d, d),
                d / 2.0,
                color(palette.shape),
            );
            let r = h * 0.14;
            p.circle(
                (w - w * 0.20 - r, h * 0.31 + r),
                r,
                4.0,
                color(palette.accent).alpha(0.8),
            );
            p.rounded(
                Rect::new(-w * 0.14, h * 0.72, w * 1.4, h * 0.62),
                h * 0.31,
                color(palette.dark),
            );
        }
        1 => {
            let d = h * 0.94;
            p.rounded(
                Rect::new(w * 1.12 - d, h * 0.18, d, d),
                d / 2.0,
                color(palette.shape),
            );
            p.rounded(
                Rect::new(w * 0.20, h * 0.10, w * 0.20, h * 0.055),
                h * 0.0275,
                color(palette.accent),
            );
            p.rounded(
                Rect::new(w * 0.26, h * 0.785, w * 0.34, h * 0.055),
                h * 0.0275,
                color(palette.accent),
            );
        }
        _ => {
            let d = h * 0.86;
            p.rounded(
                Rect::new(w * 0.42, -h * 0.18, d, d),
                h * 0.22,
                color(palette.shape),
            );
            p.rounded(
                Rect::new(w * 0.26, h * 0.68, w * 0.8, h * 0.7),
                h * 0.35,
                color(palette.accent),
            );
            let d = h * 0.14;
            p.rounded(
                Rect::new(w - w * 0.17 - d, h * 0.13, d, d),
                d / 2.0,
                color(palette.dark),
            );
        }
    }
    // Typographic mark: the short cover label sits large on the right, under the copy
    // gradient, so the poster still reads as the game even without character art.
    let label = cover_label(title);
    if label.is_empty() {
        return;
    }
    let chars = label.chars().count().max(1) as f32;
    let ascii = label.is_ascii();
    let size = if ascii {
        (h * 0.44)
            .min((w * 0.86) / (chars * 0.56))
            .clamp(56.0, 280.0)
    } else {
        (h * 0.28).min((w * 0.86) / chars).clamp(36.0, 160.0)
    };
    let font = if ascii {
        Font::new(serif_kind(), size).italic()
    } else {
        Font::ui(size).bold()
    };
    let measured = p.measure(font, &label);
    let x = (w - measured - (w * 0.055).max(18.0)).max(w * 0.04);
    let y = (h - size * 1.06).max(h * 0.14);
    p.text(font, (x, y), &label, color(palette.text).alpha(0.9));
}

/// Left-to-right ink shade plus a short bottom band, so the cream copy stays legible
/// while the right side of the sunset remains luminous.
fn paint_hero_shades(p: &mut Painter<'_>, w: f32, h: f32) {
    let ink = Color::hex(0x0B091C);
    let left = [
        ColorStop::new(ink.alpha(0.74), 0.0),
        ColorStop::new(ink.alpha(0.0), 0.62),
    ];
    p.fill_gradient(
        Rect::new(0.0, 0.0, w, h),
        0.0,
        GradientShape::Linear(90.0),
        &left,
    );
    let bottom = [
        ColorStop::new(ink.alpha(0.0), 0.0),
        ColorStop::new(ink.alpha(0.55), 1.0),
    ];
    p.fill_gradient(
        Rect::new(0.0, h * 0.62, w, h * 0.38),
        0.0,
        GradientShape::Linear(180.0),
        &bottom,
    );
}

/// The geometric cartridge cover: flat palette, one of three shape compositions, a
/// bottom ink shade and the short title label.
fn paint_cover_plate(p: &mut Painter<'_>, title: &str, w: f32, h: f32, index: usize) {
    let label = cover_label(title);
    let palette = poster_palette(title);
    let upper = title.to_ascii_uppercase();
    let variant = if upper.contains("KORO") {
        0
    } else if upper.contains("BALATRO") {
        1
    } else if upper.contains("POK") || upper.contains("FIRE") {
        2
    } else {
        ((hash_text(title) as usize) + index) % 3
    };
    let color = |hex: u32| Color::hex(hex);
    p.rounded(Rect::new(0.0, 0.0, w, h), 10.0, color(palette.bg));
    match variant {
        0 => {
            let d = h * 0.64;
            p.rounded(
                Rect::new(w + w * 0.16 - d, -h * 0.12, d, d),
                d / 2.0,
                color(palette.shape),
            );
            let ring = h * 0.24;
            p.circle(
                (w - w * 0.10 - ring / 2.0, h * 0.17 + ring / 2.0),
                ring / 2.0,
                2.0,
                color(palette.accent).alpha(0.8),
            );
            p.rounded(
                Rect::new(-w * 0.22, h * 0.66, w * 1.55, h * 0.82),
                h * 0.41,
                color(palette.dark),
            );
        }
        1 => {
            let d = h * 0.22;
            p.rounded(
                Rect::new(w * 0.13, h * 0.11, d, d),
                h * 0.06,
                color(palette.accent),
            );
            let d = h * 0.78;
            p.rounded(
                Rect::new(w * 1.25 - d, h * 0.36, d, d),
                d / 2.0,
                color(palette.shape),
            );
            p.rounded(
                Rect::new(w * 0.14, h * 0.725, w * 0.40, h * 0.045),
                h * 0.0225,
                color(palette.accent),
            );
        }
        _ => {
            let d = h * 0.66;
            p.rounded(
                Rect::new(w * 0.18, -h * 0.18, d, d),
                h * 0.18,
                color(palette.shape),
            );
            p.rounded(
                Rect::new(w * 0.07, h * 0.82, w * 0.84, h * 0.60),
                h * 0.30,
                color(palette.accent),
            );
            let d = h * 0.10;
            p.rounded(
                Rect::new(w * 0.12, h * 0.83, d, d),
                d / 2.0,
                color(palette.dark),
            );
        }
    }
    let shade = [
        ColorStop::new(Color::hex(0x000000).alpha(0.0), 0.44),
        ColorStop::new(Color::hex(0x0A0812).alpha(0.60), 1.0),
    ];
    p.fill_gradient(
        Rect::new(0.0, 0.0, w, h),
        0.0,
        GradientShape::Linear(180.0),
        &shade,
    );
    if label.is_empty() {
        return;
    }
    let ascii = label.is_ascii();
    let italic = ascii && !label.to_ascii_uppercase().contains("KORO");
    let chars = label.chars().count() as f32;
    let base = (h * 0.255).clamp(15.0, 26.0);
    let size = if chars > 9.0 {
        base * 0.62
    } else if chars > 6.0 {
        base * 0.72
    } else if chars > 4.0 {
        base * 0.86
    } else {
        base
    };
    let font = if ascii {
        let font = Font::new(serif_kind(), size);
        if italic { font.italic() } else { font }
    } else {
        Font::ui(size * 0.68).bold()
    };
    let x = if w < 70.0 { 7.0 } else { 9.0 };
    let y = (h - (if h < 80.0 { 6.0 } else { 8.0 }) - size * 1.02).max(2.0);
    p.text(font, (x, y), &label, color(palette.text));
}

/// The CPUI Home page. `App::ui` routes `Page::Home` here.
pub fn ui(app: &mut App, ui: &mut Ui<'_>) {
    let now = Instant::now();
    let lang = app.lang;
    let t = app.theme;
    let (vp_w, vp_h) = ui.window_size();
    // Keep CPUI's built-in widgets (buttons, tooltips) on the app's theme, including
    // immediately after the quick theme/language toggles below.
    ui.set_theme(t);

    // GitHub-style Esc/Back? No: Home keeps the native CPUI file dialog for Add a folder.
    let mut folder_choice: Option<PathBuf> = None;
    let mut folder_unavailable = false;
    match ui.file_dialog_outcome(FOLDER_DIALOG_KEY) {
        Some(FileDialogOutcome::Chosen(paths)) => folder_choice = paths.first().cloned(),
        Some(FileDialogOutcome::Unavailable) => folder_unavailable = true,
        _ => {}
    }
    if folder_unavailable {
        app.show_toast(
            app.lang.t("The system file dialog is unavailable"),
            ToastKind::Error,
            now,
        );
    }
    if let Some(dir) = folder_choice {
        add_library_folder(app, dir, now);
    }

    // Keyboard shortcuts for the two top-bar actions (App::ui handles the ROM dialog result).
    let mut keyboard_open_rom = false;
    let mut keyboard_settings = false;
    if ui.shortcut_pressed(Shortcut::command('o')) {
        keyboard_open_rom = true;
    }
    if ui.shortcut_pressed(Shortcut::command(',')) {
        keyboard_settings = true;
    }

    let layout = home_layout(vp_w, vp_h);
    let now_secs = crate::app::now_unix();
    let featured = app.recent.first().cloned();
    let items = shelf_items(&app.recent, &app.library, lang, now_secs);
    let library_count = app.library.len();
    let core_ok = crate::runtime::core_info().is_ok();
    let page_bg = crate::theme::canvas_color(&app.settings);
    let mut action = HomeAction::default();
    let narrow = layout.compact;
    let scrolling = layout.scroll;

    ui.column()
        .fill()
        .bg(page_bg)
        .text_color(t.foreground)
        .children(|ui| {
            top_bar(ui, app, &mut action, &layout, narrow);
            if scrolling {
                ui.scroll().w_fill().h_fill().children(|ui| {
                    body_content(
                        ui,
                        app,
                        &featured,
                        &items,
                        library_count,
                        &layout,
                        &mut action,
                        now_secs,
                        true,
                    );
                });
            } else {
                body_content(
                    ui,
                    app,
                    &featured,
                    &items,
                    library_count,
                    &layout,
                    &mut action,
                    now_secs,
                    false,
                );
            }
            footer(ui, &t, lang, vp_w, core_ok, layout.pad_x);
        });

    // Apply collected actions after the tree; each mutates shared App state once.
    if action.toggle_theme {
        app.settings.theme = app.settings.theme.toggled();
        let _ = app.settings.save();
        app.apply_settings();
        ui.set_theme(app.theme);
        return;
    }
    if action.cycle_language {
        app.settings.language = next_language(app.settings.language);
        let _ = app.settings.save();
        app.apply_settings();
        ui.set_theme(app.theme);
        return;
    }
    if keyboard_settings {
        app.set_page(Page::Settings);
        return;
    }
    if keyboard_open_rom || action.open_rom {
        app.open_rom_dialog(ui);
    }
    if action.add_folder {
        ui.show_file_dialog(
            FOLDER_DIALOG_KEY,
            FileDialog::open_folder().title(lang.t("Add a folder")),
        );
    }
    if let Some(path) = action.open_path {
        let _ = app.open_rom_ui(&path, now);
    }
    if let Some(page) = action.nav {
        app.set_page(page);
    }

    // Toast overlay (App::ui does not draw toasts globally; each view shows its own).
    if let Some(toast) = app.toast.as_ref() {
        let accent = match toast.kind {
            ToastKind::Error => app.theme.danger,
            ToastKind::Success => app.theme.success,
            ToastKind::Info => app.theme.accent,
        };
        let icon = match toast.kind {
            ToastKind::Error => IconName::Warning,
            ToastKind::Success => IconName::Check,
            ToastKind::Info => IconName::Info,
        };
        let message = toast.message.clone();
        ui.overlay(Place::At(24.0, (vp_h - 58.0).max(12.0)))
            .px(13.0)
            .py(9.0)
            .bg_surface()
            .rounded(10.0)
            .bordered()
            .shadow_md()
            .children(|ui| {
                ui.row().gap(8.0).items_center().children(|ui| {
                    ui.icon(icon).size(14.0).text_color(accent);
                    ui.text(message)
                        .text_size(12.5)
                        .line_height(16.0)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(accent);
                });
            });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::{AppOptions, LogTarget};
    use crate::settings::{RecentEntry, Settings, ThemeMode};
    use cpui::{Context, Offscreen};

    fn game(path: &str, title: &str, platform: Platform, size: u64) -> GameInfo {
        GameInfo {
            path: PathBuf::from(path),
            title: title.to_string(),
            platform,
            size,
            game_code: None,
        }
    }

    fn recent(path: &str, title: &str, platform: Platform, last_played: u64) -> RecentEntry {
        RecentEntry {
            path: PathBuf::from(path),
            title: title.to_string(),
            platform,
            last_played,
        }
    }

    #[test]
    fn wide_layout_fills_the_default_and_minimum_windows() {
        for (w, h) in [
            (1280.0, 720.0),
            (1040.0, 660.0),
            (1320.0, 800.0),
            (1920.0, 1080.0),
        ] {
            let layout = home_layout(w, h);
            assert!(!layout.compact, "{w}x{h} should use the two-column shelf");
            assert!(!layout.scroll, "{w}x{h} should fit without scrolling");
            // The poster keeps the handheld 10:9 shape at every size.
            assert!((layout.hero_w / layout.hero_h - 10.0 / 9.0).abs() < 0.001);
            // Poster, gap and shelf tile the padded content width exactly.
            let content_w = w - 2.0 * layout.pad_x;
            let used = layout.hero_w + layout.gap + layout.shelf_w;
            assert!(
                (used - content_w).abs() < 0.5,
                "{w}x{h}: used {used} vs {content_w}"
            );
            // The poster plus top bar, footer and padding fit the window height.
            let used_h = TOPBAR_HEIGHT + 16.0 + layout.hero_h + 16.0 + FOOTER_HEIGHT;
            assert!(used_h <= h + 0.01, "{w}x{h}: used_h {used_h}");
            // The shelf never collapses below a readable column.
            assert!(layout.shelf_w >= 280.0);
            assert!(layout.hero_h <= 760.0);
        }
        let default = home_layout(1280.0, 720.0);
        assert!((default.hero_h - 582.0).abs() < 0.01);
        assert!((default.hero_w - 646.6667).abs() < 0.01);
        assert!((default.shelf_w - 519.3333).abs() < 0.01);
        let minimum = home_layout(1040.0, 660.0);
        assert!((minimum.hero_h - 522.0).abs() < 0.01);
        assert!((minimum.shelf_w - 378.0).abs() < 0.01);
        // The 1920x1080 window caps the poster height and gives the shelf the rest.
        let large = home_layout(1920.0, 1080.0);
        assert_eq!(large.hero_h, 760.0);
        assert!(large.shelf_w > 900.0);
    }

    #[test]
    fn narrow_or_very_short_windows_stack_and_scroll() {
        let compact = home_layout(800.0, 600.0);
        assert!(compact.compact && compact.scroll);
        // Compact: poster takes the content width (capped) and the shelf sits below.
        assert_eq!(compact.shelf_w, 800.0 - 2.0 * compact.pad_x);
        assert_eq!(compact.hero_w, 744.0);
        assert!((compact.hero_h - 669.6).abs() < 0.01);
        // Very small windows use the smaller page padding and still fit their content width.
        let tiny = home_layout(480.0, 320.0);
        assert!(tiny.compact && tiny.scroll);
        assert_eq!(tiny.pad_x, 18.0);
        assert_eq!(tiny.hero_w, 444.0);
        assert_eq!(tiny.shelf_w, 444.0);
        // A wide but very short window keeps two columns and scrolls rather than clipping.
        let short = home_layout(1280.0, 360.0);
        assert!(!short.compact);
        assert!(short.scroll);
        assert!(short.hero_h >= 220.0);
        assert!(short.hero_w + short.gap + short.shelf_w <= 1200.5);
        // Just above the scroll threshold the same window fits exactly.
        let fitting = home_layout(1280.0, 430.0);
        assert!(!fitting.scroll);
        let used_h = TOPBAR_HEIGHT + 16.0 + fitting.hero_h + 16.0 + FOOTER_HEIGHT;
        assert!(used_h <= 430.0);
    }

    #[test]
    fn shelf_prefers_recent_games_then_fills_from_the_library() {
        let now = 1_700_000_000u64;
        let recent_entries = vec![
            recent("C:/Games/KORO.gbc", "KORO", Platform::Gbc, now - 20),
            recent(
                "C:/Games/Fire.gba",
                "Pokemon Fire",
                Platform::Gba,
                now - 2 * 60,
            ),
        ];
        let library = vec![
            game("C:/Games/Fire.gba", "Pokemon Fire", Platform::Gba, 1024),
            game("C:/Games/Zelda.gbc", "Zelda", Platform::Gbc, 4096),
            game("C:/Games/Alpha.gb", "Alpha", Platform::Gb, 8192),
            game("C:/Games/Mid.gba", "Mid", Platform::Gba, 2048),
        ];
        let items = shelf_items(&recent_entries, &library, Lang::En, now);
        assert_eq!(items.len(), 3);
        // Recent entries stay in recency order with a relative timestamp.
        assert_eq!(items[0].title, "KORO");
        assert_eq!(items[0].meta, "Just now");
        assert_eq!(items[1].title, "Pokemon Fire");
        assert_eq!(items[1].meta, "2m ago");
        // The third slot comes from the library: alphabetical, never the duplicate recent.
        assert_eq!(items[2].title, "Alpha");
        assert_eq!(items[2].meta, format_size(8192));
        assert!(
            items
                .iter()
                .filter(|item| item.title == "Pokemon Fire")
                .count()
                == 1
        );

        // With no history, the shelf is the first three library games sorted by title.
        let items = shelf_items(&[], &library, Lang::En, now);
        let titles: Vec<&str> = items.iter().map(|item| item.title.as_str()).collect();
        assert_eq!(titles, vec!["Alpha", "Mid", "Pokemon Fire"]);

        // At most three recent entries are kept even if more were stored.
        let many: Vec<RecentEntry> = (0..6)
            .map(|index| {
                recent(
                    &format!("C:/Games/G{index}.gb"),
                    &format!("Game {index}"),
                    Platform::Gb,
                    now - index as u64,
                )
            })
            .collect();
        let items = shelf_items(&many, &library, Lang::En, now);
        assert_eq!(items.len(), 3);
        assert_eq!(items[2].title, "Game 2");
    }

    #[test]
    fn editorial_titles_palettes_and_language_cycle_are_deterministic() {
        assert!(is_koro("KORO"));
        assert!(is_koro("koro-sunset"));
        assert!(!is_koro("Pokemon Fire"));
        assert_eq!(display_title("pokemon-fire"), "POKEMON");
        assert_eq!(display_title("Tetris"), "TETRIS");
        assert_eq!(display_title("KORO"), "KORO");
        assert_eq!(display_title("  Pokémon  "), "Pokémon");
        assert_eq!(cover_label("Pokemon Fire"), "Fire");
        assert_eq!(cover_label("BALATRO"), "Balatro");
        assert_eq!(cover_label("KORO"), "KORO");
        assert_eq!(cover_label("tetris"), "Tetris");
        assert_eq!(poster_palette("KORO").bg, 0xE95829);
        assert_eq!(poster_palette("Pokemon Fire").bg, 0x1D2A78);
        assert_eq!(poster_palette("Balatro").bg, 0x5A1626);
        let a = poster_palette("Some Homebrew");
        let b = poster_palette("Some Homebrew");
        assert_eq!(a.bg, b.bg);
        assert_eq!(hash_text("KORO"), hash_text("KORO"));
        assert_ne!(hash_text("KORO"), hash_text("Fire"));
        // The quick language button cycles through every option and wraps to System.
        let mut language = Language::System;
        let mut seen = Vec::new();
        for _ in 0..Language::ALL.len() {
            assert!(!seen.contains(&language));
            seen.push(language);
            language = next_language(language);
        }
        assert_eq!(language, Language::System);
        assert_eq!(next_language(Language::System), Language::English);
        assert_eq!(next_language(Language::Russian), Language::System);
    }

    #[test]
    fn embedded_koro_art_decodes_as_a_ten_by_nine_poster() {
        let bitmap = koro_scene().expect("embedded koro_scene_8x.png must decode");
        assert_eq!(bitmap.size(), (1280, 1152));
        let (w, h) = bitmap.size();
        assert_eq!(u64::from(w) * 9, u64::from(h) * 10);
        // Decoded once: repeated calls reuse the same cached bitmap.
        assert!(std::ptr::eq(bitmap, koro_scene().unwrap()));
    }

    struct Snapshot {
        width: u32,
        height: u32,
        pixels: Vec<u32>,
    }

    fn render_home(
        theme_mode: ThemeMode,
        recent: Vec<RecentEntry>,
        library: Vec<GameInfo>,
        width: u32,
        height: u32,
    ) -> Snapshot {
        let mut settings = Settings::default();
        settings.theme = theme_mode;
        settings.language = Language::English;
        settings.recent = recent;
        settings.library_dirs = Vec::new(); // no disk scan in tests
        let options = AppOptions {
            log: LogTarget::None,
            audio_enabled: false,
            ..AppOptions::default()
        };
        let mut app = App::with_settings(settings, options);
        app.page = Page::Home;
        app.library = library;
        let (font_set, _kinds) = crate::fonts::font_set();
        let mut target = Offscreen::with_fonts(width as f32, height as f32, 1.0, &font_set)
            .map_err(|err| format!("{err}"))
            .expect("create offscreen target");
        let mut ctx = Context::new(app.theme);
        // Frame 1 lays out and paints; frames 2-3 settle layout and font caches.
        for _ in 0..3 {
            let _ = ctx.frame(&mut target, &mut app);
        }
        let snapshot = target.snapshot();
        Snapshot {
            width: snapshot.width,
            height: snapshot.height,
            pixels: snapshot.pixels.clone(),
        }
    }

    fn unique_colors(snapshot: &Snapshot) -> usize {
        snapshot
            .pixels
            .iter()
            .copied()
            .collect::<std::collections::HashSet<_>>()
            .len()
    }

    fn warm_pixels(snapshot: &Snapshot) -> usize {
        snapshot
            .pixels
            .iter()
            .filter(|pixel| {
                let r = (*pixel >> 16) & 0xFF;
                let g = (*pixel >> 8) & 0xFF;
                let b = *pixel & 0xFF;
                r > 190 && (60..=160).contains(&g) && b < 140
            })
            .count()
    }

    fn write_preview(name: &str, snapshot: &Snapshot) {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("target")
            .join("home-preview");
        std::fs::create_dir_all(&dir).expect("create preview dir");
        let mut rgba = Vec::with_capacity(snapshot.pixels.len() * 4);
        for &pixel in &snapshot.pixels {
            rgba.extend_from_slice(&[
                ((pixel >> 16) & 0xFF) as u8,
                ((pixel >> 8) & 0xFF) as u8,
                (pixel & 0xFF) as u8,
                ((pixel >> 24) & 0xFF) as u8,
            ]);
        }
        let png = cpui_render::png::encode(snapshot.width, snapshot.height, &rgba);
        std::fs::write(dir.join(name), png).expect("write preview png");
    }

    #[test]
    fn home_renders_the_koro_poster_light_dark_and_typographic_fallback() {
        let now = crate::app::now_unix();
        let koro_recent = vec![
            recent(
                "C:/Games/KORO.gbc",
                "KORO",
                Platform::Gbc,
                now.saturating_sub(125),
            ),
            recent(
                "C:/Games/Fire.gba",
                "Pokemon Fire",
                Platform::Gba,
                now.saturating_sub(3_700),
            ),
            recent(
                "C:/Games/Balatro.gba",
                "Balatro",
                Platform::Gba,
                now.saturating_sub(90_000),
            ),
        ];
        let fire_recent = vec![
            recent(
                "C:/Games/Fire.gba",
                "Pokemon Fire",
                Platform::Gba,
                now.saturating_sub(125),
            ),
            recent(
                "C:/Games/KORO.gbc",
                "KORO",
                Platform::Gbc,
                now.saturating_sub(3_700),
            ),
            recent(
                "C:/Games/Tetris.gb",
                "Tetris",
                Platform::Gb,
                now.saturating_sub(90_000),
            ),
        ];
        let library = vec![
            game("C:/Games/Tetris.gb", "Tetris", Platform::Gb, 32_768),
            game("C:/Games/Zelda.gbc", "Zelda", Platform::Gbc, 524_288),
        ];

        let dark_koro = render_home(
            ThemeMode::Dark,
            koro_recent.clone(),
            library.clone(),
            1280,
            720,
        );
        assert_eq!((dark_koro.width, dark_koro.height), (1280, 720));
        assert_eq!(dark_koro.pixels.len(), 1280 * 720);
        // The KORO sunset art is visibly painted: many warm sunset pixels and colours.
        assert!(
            warm_pixels(&dark_koro) > 5_000,
            "warm pixels: {}",
            warm_pixels(&dark_koro)
        );
        assert!(unique_colors(&dark_koro) > 200);

        let light_koro = render_home(ThemeMode::Light, koro_recent, library.clone(), 1280, 720);
        // The page canvas swaps with the theme (warm ink vs warm paper).
        assert_ne!(dark_koro.pixels[0], light_koro.pixels[0]);
        assert!(unique_colors(&light_koro) > 200);

        let dark_fire = render_home(ThemeMode::Dark, fire_recent, library, 1280, 720);
        assert!(unique_colors(&dark_fire) > 120);
        // KORO art vs typographic Fire poster must be visibly different frames.
        assert_ne!(dark_koro.pixels, dark_fire.pixels);
        // The fallback poster's blue field should be present in quantity.
        let blue_pixels = dark_fire
            .pixels
            .iter()
            .filter(|pixel| {
                let r = (*pixel >> 16) & 0xFF;
                let g = (*pixel >> 8) & 0xFF;
                let b = *pixel & 0xFF;
                b > r + 30 && b > g
            })
            .count();
        assert!(blue_pixels > 5_000, "blue poster pixels: {blue_pixels}");

        let empty = render_home(ThemeMode::Dark, Vec::new(), Vec::new(), 1280, 720);
        assert!(
            unique_colors(&empty) > 100,
            "empty state renders the poster + chrome"
        );
        assert!(
            warm_pixels(&empty) > 5_000,
            "empty state still shows the KORO poster"
        );

        if std::env::var_os("MIYU_DESKTOP_HOME_PREVIEW").is_some() {
            write_preview("koro-dark-1280x720.png", &dark_koro);
            write_preview("koro-light-1280x720.png", &light_koro);
            write_preview("fire-dark-1280x720.png", &dark_fire);
            write_preview("empty-dark-1280x720.png", &empty);
        }
    }

    #[test]
    fn home_renders_at_the_minimum_and_compact_sizes() {
        let now = crate::app::now_unix();
        let recent = vec![
            recent(
                "C:/Games/KORO.gbc",
                "KORO",
                Platform::Gbc,
                now.saturating_sub(125),
            ),
            recent(
                "C:/Games/Fire.gba",
                "Pokemon Fire",
                Platform::Gba,
                now.saturating_sub(3_700),
            ),
        ];
        let library = vec![game("C:/Games/Zelda.gbc", "Zelda", Platform::Gbc, 524_288)];

        let minimum = render_home(ThemeMode::Dark, recent.clone(), library.clone(), 1040, 660);
        assert_eq!((minimum.width, minimum.height), (1040, 660));
        assert!(unique_colors(&minimum) > 200);

        // Compact width: poster stacks above the shelf and the page scrolls.
        let compact = render_home(ThemeMode::Light, recent.clone(), library.clone(), 800, 600);
        assert_eq!((compact.width, compact.height), (800, 600));
        assert!(unique_colors(&compact) > 200);
        assert_ne!(minimum.pixels[0], compact.pixels[0]);

        // The CPUI window's minimum size still paints (scrolling rather than clipping).
        let tiny = render_home(ThemeMode::Dark, recent, library, 480, 320);
        assert_eq!((tiny.width, tiny.height), (480, 320));
        assert!(unique_colors(&tiny) > 100);

        if std::env::var_os("MIYU_DESKTOP_HOME_PREVIEW").is_some() {
            write_preview("koro-dark-1040x660.png", &minimum);
            write_preview("koro-light-800x600.png", &compact);
            write_preview("koro-dark-480x320.png", &tiny);
        }
    }
}
