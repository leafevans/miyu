// SPDX-License-Identifier: MPL-2.0
//! Home: a game-first editorial shelf.
//!
//! The latest played game becomes a full-bleed poster with one clear Resume
//! action; the rest of the library is a quiet index on the right. There are no
//! marketing cards or feature strips here. With nothing played yet, the same
//! poster becomes the first-run invitation.

use std::path::Path;

use gpui::prelude::*;
use gpui::{
    AnyElement, BoxShadow, ClickEvent, Context, Div, FontWeight, Hsla, IntoElement, ObjectFit,
    ParentElement, Styled, Window, div, img, linear_color_stop, linear_gradient, px, relative, rgb,
    rgba,
};

use super::{
    contains_ignore_ascii_case, cover_label, display_title, platform_upper, rel_time_at, same_rom,
    serif_family, uses_latin_serif,
};
use crate::app::{AppView, MAIN_PAD_BOTTOM, MAIN_PAD_X, Page, SIDEBAR_WIDTH, TITLEBAR_HEIGHT};
use crate::browser::BrowserMode;
use crate::icons::{self, icon_c};
use crate::library::{GameInfo, Platform, format_size};
use crate::settings::RecentEntry;
use crate::theme::{FONT_MONO, FONT_SANS, FONT_SERIF, type_scale};

const HERO_CREAM: u32 = 0xFBF4E5;
const HERO_ORANGE: u32 = 0xFF7A4B;
/// Quiet keyboard-legend footer height.
const HOME_FOOTER_H: f32 = 42.0;
/// Error banner block: 2 px top pad + 40 px strip + 10 px bottom margin.
const HOME_ERROR_BLOCK_H: f32 = 52.0;
const HOME_MIN_HERO_W: f32 = 340.0;
const HOME_MIN_SHELF_W: f32 = 248.0;
/// Width kept free to the right of the poster for the shelf + gap.
const HOME_SHELF_RESERVED_W: f32 = 296.0;
const HERO_ASPECT: f32 = 160.0 / 144.0;
/// Hover wash on home shelf/add rows: surface_hover composited over bg. Kept
/// below 0.5 so muted meta copy still clears WCAG AA on the hovered row.
const SHELF_ROW_HOVER_ALPHA: f32 = 0.42;
/// Half-opacity keycap bed in the footer hint legend.
const KEYCAP_BG_ALPHA: f32 = 0.5;
/// Poster title floors for very long titles: still a headline, but small
/// enough to keep a ~28-character Latin title on one line at 1040 px.
const HERO_TITLE_MIN_SERIF: f32 = 32.0;
const HERO_TITLE_MIN_SANS: f32 = 24.0;
/// Shelf cartridge radius and hero poster radius. GPUI 0.3 clips overflow
/// rectangularly only, so every full-bleed layer of these rounded surfaces
/// carries the same radius itself and art shapes stay clear of the corners.
const COVER_RADIUS: f32 = 10.0;
const HERO_RADIUS: f32 = 24.0;

/// One row of the home shelf. Borrows title/path from the recent list or the
/// library so rendering does not clone every game's path and title per frame;
/// only the derived meta label is owned.
#[derive(Clone)]
struct ShelfItem<'a> {
    path: &'a Path,
    title: &'a str,
    platform: Platform,
    meta: String,
}

/// Resolved geometry for the home poster + shelf at one viewport size.
#[derive(Clone, Copy, Debug, PartialEq)]
struct HomeLayout {
    pad_x: f32,
    gap: f32,
    available_h: f32,
    hero_w: f32,
    hero_h: f32,
    hero_pad: f32,
    shelf_w: f32,
    row_title: f32,
    row_h: f32,
    row_gap: f32,
    cover_w: f32,
    cover_h: f32,
    play_size: f32,
    show_platform_long: bool,
}

/// Pure home layout shared by the renderer and its regression tests.
///
/// Horizontal padding is the same `MAIN_PAD_X` the title bar, Library and
/// Settings use at every window width, so the poster, shelf and breadcrumb
/// share one left edge at the 1040 px minimum (it used to drop to 28 px below
/// 1160 px while the title bar stayed at 40 px).
fn home_layout(vp_w: f32, vp_h: f32, has_error: bool, row_count: usize) -> HomeLayout {
    let pad_x = MAIN_PAD_X;
    let inner_w = (vp_w - SIDEBAR_WIDTH - 2.0 * pad_x).max(320.0);
    let error_h = if has_error { HOME_ERROR_BLOCK_H } else { 0.0 };
    let gap = if inner_w < 1000.0 {
        24.0
    } else if inner_w < 1300.0 {
        34.0
    } else {
        38.0
    };
    let available_h =
        (vp_h - TITLEBAR_HEIGHT - MAIN_PAD_BOTTOM - HOME_FOOTER_H - error_h - 18.0).max(340.0);
    let max_hero_w = (inner_w - gap - HOME_SHELF_RESERVED_W).max(HOME_MIN_HERO_W);
    let target_h = available_h.min(760.0);
    let hero_w = (target_h * HERO_ASPECT)
        .min(max_hero_w)
        .min(inner_w * 0.62)
        .max(HOME_MIN_HERO_W);
    let hero_h = hero_w * 0.9;
    let shelf_w = (inner_w - gap - hero_w).max(HOME_MIN_SHELF_W);
    let row_title = if shelf_w < 360.0 {
        24.0
    } else if shelf_w < 460.0 {
        27.0
    } else {
        30.0
    };
    let hero_pad = (hero_w * 0.047).clamp(22.0, 40.0);
    let rows_budget = (hero_h - 42.0 - 60.0).max(120.0);
    let row_h = (rows_budget / row_count.max(1) as f32).clamp(94.0, 148.0);
    let cover_h = (row_h - 26.0).clamp(62.0, 108.0);
    let cover_w = (cover_h * 0.8).round();
    HomeLayout {
        pad_x,
        gap,
        available_h,
        hero_w,
        hero_h,
        hero_pad,
        shelf_w,
        row_title,
        row_h,
        row_gap: if shelf_w < 360.0 { 11.0 } else { 15.0 },
        cover_w,
        cover_h,
        play_size: if shelf_w < 340.0 { 28.0 } else { 32.0 },
        show_platform_long: shelf_w >= 440.0,
    }
}

/// Single-line poster title size for the available hero width.
///
/// Serif Latin copy is estimated at 0.54 em per glyph (the Instrument Serif
/// caps average measured on the reference poster); CJK/sans copy at 1 em per
/// glyph. The old fixed 52 px / 38 px floors defeated the fit calculation for
/// long file-stem titles, which then ellipsized at a monumental size; the
/// lower floors keep them on one line.
fn hero_title_size(hero_w: f32, hero_pad: f32, serif: bool, chars: usize) -> f32 {
    let base = (hero_w * 0.195).clamp(84.0, 160.0);
    let usable = (hero_w - 2.0 * hero_pad).max(160.0);
    let chars = chars.max(1) as f32;
    if serif {
        base.min(usable / (chars * 0.54)).max(HERO_TITLE_MIN_SERIF)
    } else {
        (base * 0.58).min(usable / chars).max(HERO_TITLE_MIN_SANS)
    }
}

/// Case-insensitive title order without allocating lowercased copies.
fn title_less(a: &str, b: &str) -> bool {
    // Fast path for ASCII titles (nearly all ROM headers): compare lowercased
    // bytes without building lowercase Strings or walking char iterators.
    if a.is_ascii() && b.is_ascii() {
        let (a, b) = (a.as_bytes(), b.as_bytes());
        let common = a.len().min(b.len());
        for i in 0..common {
            let x = a[i].to_ascii_lowercase();
            let y = b[i].to_ascii_lowercase();
            if x != y {
                return x < y;
            }
        }
        return a.len() < b.len();
    }
    let mut ai = a.chars().flat_map(char::to_lowercase);
    let mut bi = b.chars().flat_map(char::to_lowercase);
    loop {
        match (ai.next(), bi.next()) {
            (Some(x), Some(y)) if x == y => continue,
            (Some(x), Some(y)) => return x < y,
            (None, Some(_)) => return true,
            (Some(_), None) | (None, None) => return false,
        }
    }
}

/// One pass of the shelf selection. `fuzzy[i]` enables normalized path
/// matching for `recent[i]`; `exact_matched[i]` records that a library game
/// carried that recent entry's exact stored path.
fn select_library_shelf<'a>(
    library: &'a [GameInfo],
    recent: &[RecentEntry],
    limit: usize,
    fuzzy: &[bool],
    exact_matched: &mut [bool],
) -> Vec<&'a GameInfo> {
    let mut picked: Vec<&'a GameInfo> = Vec::with_capacity(limit);
    let insert_sorted = |picked: &mut Vec<&'a GameInfo>, game: &'a GameInfo| {
        picked.push(game);
        let mut i = picked.len() - 1;
        while i > 0 && title_less(&picked[i].title, &picked[i - 1].title) {
            picked.swap(i, i - 1);
            i -= 1;
        }
    };
    for game in library {
        let mut skip = false;
        for (index, entry) in recent.iter().enumerate() {
            if entry.path == game.path {
                exact_matched[index] = true;
                skip = true;
                break;
            }
            if fuzzy.get(index).copied().unwrap_or(false) && same_rom(&entry.path, &game.path) {
                skip = true;
                break;
            }
        }
        if skip {
            continue;
        }
        if picked.len() < limit {
            insert_sorted(&mut picked, game);
        } else if picked
            .last()
            .is_some_and(|last| title_less(&game.title, &last.title))
        {
            picked.pop();
            insert_sorted(&mut picked, game);
        }
    }
    picked
}

/// At most `limit` library games that are not already on the shelf, ordered
/// by case-insensitive title with library order as the tie-break.
///
/// One O(n·limit) pass with a tiny insertion-sorted window and exact path
/// comparison only. The old path cloned the whole library, collected and
/// sorted every title with a fresh lowercase String per comparison then kept
/// three. Normalized path matching (for a recent ROM stored under different
/// casing/separators) is a rare second pass, not per-frame work.
fn pick_library_shelf<'a>(
    library: &'a [GameInfo],
    recent: &[RecentEntry],
    limit: usize,
) -> Vec<&'a GameInfo> {
    if limit == 0 {
        return Vec::new();
    }
    // Exclude *every* recent game already on the shelf (the shelf shows the
    // newest three), independent of how many filler slots remain. Truncating
    // this set to `limit` let a recent game fill a filler slot as a duplicate
    // whenever two recents left one open slot.
    let recent = &recent[..recent.len().min(3)];
    let mut exact_matched = vec![false; recent.len()];
    let picked = select_library_shelf(library, recent, limit, &[], &mut exact_matched);
    if exact_matched.iter().all(|matched| *matched) {
        return picked;
    }
    // A recent entry is not in the library under its exact stored path (case,
    // separator or verbatim-prefix difference): redo with normalized matching.
    let fuzzy = vec![true; recent.len()];
    let mut ignored = vec![false; recent.len()];
    select_library_shelf(library, recent, limit, &fuzzy, &mut ignored)
}

struct PosterPalette {
    bg: u32,
    shape: u32,
    accent: u32,
    dark: u32,
    text: u32,
}

fn hash_text(text: &str) -> u64 {
    // FNV-1a: deterministic across runs, so a game's cover never changes colour.
    let mut hash = 0xcbf2_9ce4_8422_2325u64;
    for byte in text.as_bytes() {
        hash ^= *byte as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

/// Palette + composition for a home cover plate.
///
/// Special shelf names keep their reference art; every other plate is derived
/// from the title alone and never from the row index, so a game keeps its
/// cover when the recent list reorders it. `POK` alone selects the Pokémon
/// palette (previously any title containing `FIRE`, e.g. Fire Emblem, inherited
/// it too).
fn plate_style(title: &str) -> (usize, usize) {
    if contains_ignore_ascii_case(title, "KORO") {
        (0, 0)
    } else if contains_ignore_ascii_case(title, "BALATRO") {
        (1, 1)
    } else if contains_ignore_ascii_case(title, "POK") {
        (2, 2)
    } else {
        let hash = hash_text(title);
        ((hash % 6) as usize, (hash % 3) as usize)
    }
}

fn poster_palette(title: &str) -> PosterPalette {
    match plate_style(title).0 {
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
        4 => PosterPalette {
            bg: 0xE7D7B8,
            shape: 0x1D2A78,
            accent: 0xE95829,
            dark: 0x1A1613,
            text: 0x1A1613,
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
    contains_ignore_ascii_case(title, "KORO")
}

impl AppView {
    pub(crate) fn render_home(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let theme = self.theme();
        let lang = self.lang;
        // Borrow the lists for this render instead of cloning the whole
        // library + recent list every frame; only per-row derived labels and
        // the clicked path are owned.
        let recent = &self.recent;
        let library = &self.library;
        let error = self.error.clone();
        // One clock read per frame so every relative-time label agrees.
        let now = crate::app::now_unix();

        let vp = window.viewport_size();
        let vp_w = f32::from(vp.width);
        let vp_h = f32::from(vp.height);
        let has_error = error.is_some();

        // ---- Shelf items: recent games first, then the rest of the library. ----
        let recent_shown = recent.len().min(3);
        let mut shelf_items: Vec<ShelfItem> = recent
            .iter()
            .take(recent_shown)
            .map(|entry| ShelfItem {
                path: &entry.path,
                title: &entry.title,
                platform: entry.platform,
                meta: rel_time_at(lang, now, entry.last_played),
            })
            .collect();
        shelf_items.extend(
            pick_library_shelf(library, recent, 3 - recent_shown)
                .into_iter()
                .map(|game| ShelfItem {
                    path: &game.path,
                    title: &game.title,
                    platform: game.platform,
                    meta: format_size(game.size),
                }),
        );
        let layout = home_layout(vp_w, vp_h, has_error, shelf_items.len().max(1));
        debug_assert!(layout.available_h >= 340.0);
        let HomeLayout {
            pad_x,
            gap,
            hero_w,
            hero_h,
            hero_pad,
            shelf_w,
            row_title,
            row_h,
            row_gap,
            cover_w,
            cover_h,
            play_size,
            show_platform_long,
            ..
        } = layout;

        let featured: Option<RecentEntry> = recent.first().cloned();
        let (kicker, hero_title, meta_platform, meta_text) = match &featured {
            Some(entry) => (
                format!("{} · SAVE 01", lang.t("Continue playing")),
                display_title(&entry.title),
                Some(entry.platform),
                Some(rel_time_at(lang, now, entry.last_played)),
            ),
            None => (
                lang.t("NEW SESSION").to_string(),
                "Miyu".to_string(),
                None,
                Some(lang.t("Choose a ROM and press start").to_string()),
            ),
        };
        // Game titles use the paired display serif: Fraunces for Latin copy,
        // Noto Serif SC for Chinese/Japanese; Cyrillic stays on the UI sans.
        let hero_family = if featured.is_none() {
            Some(FONT_SERIF)
        } else {
            serif_family(&hero_title)
        };
        let hero_latin = featured.is_none() || uses_latin_serif(&hero_title);
        let hero_title_size =
            hero_title_size(hero_w, hero_pad, hero_latin, hero_title.chars().count());
        let use_scene = featured.as_ref().is_none_or(|entry| is_koro(&entry.title));

        // ---- Error strip (above the poster, does not overlay the art). ----
        let error_el: Option<AnyElement> = error.map(|error| {
            let dismiss = icon_c(icons::X, 13.0, rgb(theme.danger));
            div()
                .id("home-error")
                .flex()
                .items_center()
                .gap(px(9.0))
                .h(px(40.0))
                .w_full()
                .mb(px(10.0))
                .px(px(12.0))
                .rounded(px(11.0))
                .bg(rgb(theme.danger_soft))
                .border_1()
                .border_color(rgb(theme.danger).opacity(0.32))
                .flex_none()
                .child(icon_c(icons::ALERT, 15.0, rgb(theme.danger)))
                .child(
                    div()
                        .flex_1()
                        .min_w(px(0.0))
                        .overflow_hidden()
                        .text_ellipsis()
                        .text_size(px(type_scale::DETAIL))
                        .line_height(relative(1.3))
                        .font_family(FONT_SANS)
                        .text_color(rgb(theme.danger))
                        .child(error),
                )
                .child(
                    div()
                        .id("home-error-dismiss")
                        .flex()
                        .items_center()
                        .justify_center()
                        .size(px(32.0))
                        .flex_none()
                        .rounded(px(8.0))
                        .cursor_pointer()
                        .hover(|style| style.bg(rgba(0xFFFFFF18)))
                        .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.clear_error(cx)))
                        .child(dismiss),
                )
                .into_any_element()
        });

        // ---- Hero poster. ----
        let mut hero = div()
            .relative()
            .w(px(hero_w))
            .h(px(hero_h))
            .flex_none()
            .rounded(px(HERO_RADIUS))
            .overflow_hidden()
            .bg(rgb(0x141127))
            .shadow(vec![
                BoxShadow::new(px(0.0), px(30.0), Hsla::from(rgba(0x00000070)))
                    .blur_radius(px(52.0)),
                BoxShadow::new(px(0.0), px(4.0), Hsla::from(rgba(0x00000024)))
                    .blur_radius(px(14.0)),
            ]);

        if use_scene {
            hero = hero.child(
                div()
                    .absolute()
                    .top(px(0.0))
                    .left(px(0.0))
                    .w(px(hero_w))
                    .h(px(hero_h))
                    .child(
                        img("art/koro_scene_8x.png")
                            .w(px(hero_w))
                            .h(px(hero_h))
                            .object_fit(ObjectFit::Cover)
                            // GPUI clips overflow only rectangularly; the image
                            // carries the hero radius so it cannot square off the
                            // poster's rounded corners.
                            .rounded(px(HERO_RADIUS)),
                    ),
            );
        } else {
            hero = hero.child(hero_abstract(
                &featured
                    .as_ref()
                    .map(|entry| entry.title.clone())
                    .unwrap_or_default(),
                hero_w,
                hero_h,
            ));
        }

        // Keep the sunset luminous on the right while the copy side reads
        // cleanly: a full-height horizontal shade (no seams), plus a short
        // bottom band under the action. Both reach transparent at their ends.
        hero = hero
            .child(
                div()
                    .absolute()
                    .inset_0()
                    .rounded(px(HERO_RADIUS))
                    .bg(linear_gradient(
                        90.0,
                        linear_color_stop(rgba(0x0B091CB3), 0.0),
                        linear_color_stop(rgba(0x0B091C00), 1.0),
                    )),
            )
            .child(
                div()
                    .absolute()
                    .bottom_0()
                    .left_0()
                    .right_0()
                    .h(px(hero_h * 0.24))
                    .rounded(px(HERO_RADIUS))
                    .bg(linear_gradient(
                        180.0,
                        linear_color_stop(rgba(0x0B091C00), 0.0),
                        linear_color_stop(rgba(0x0B091C80), 1.0),
                    )),
            );

        // Copy block: top = kicker, title, metadata; bottom = primary action.
        let mut title_el = div()
            .mt(px((hero_h * 0.035).clamp(10.0, 24.0)))
            .max_w(px((hero_w - 2.0 * hero_pad).max(120.0)))
            .overflow_hidden()
            .whitespace_nowrap()
            .text_ellipsis()
            .text_color(rgb(HERO_CREAM))
            .child(hero_title);
        title_el = match hero_family {
            Some(family) if family == FONT_SERIF => title_el
                .font_family(family)
                .italic()
                .font_weight(FontWeight::NORMAL)
                .text_size(px(hero_title_size))
                .line_height(relative(0.82)),
            Some(family) => title_el
                .font_family(family)
                .font_weight(FontWeight::NORMAL)
                .text_size(px(hero_title_size))
                .line_height(relative(1.04)),
            None => title_el
                .font_family(FONT_SANS)
                .font_weight(FontWeight::BOLD)
                .text_size(px(hero_title_size))
                .line_height(relative(1.02)),
        };

        let mut meta_row = div()
            .flex()
            .items_center()
            .gap(px(9.0))
            .mt(px((hero_h * 0.035).clamp(12.0, 24.0)))
            .child(
                div()
                    .size(px(5.0))
                    .rounded_full()
                    .bg(rgb(HERO_ORANGE))
                    .flex_none(),
            );
        if let Some(platform) = meta_platform {
            meta_row = meta_row.child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .h(px(23.0))
                    .px(px(7.0))
                    .rounded(px(4.0))
                    .border_1()
                    .border_color(rgba(0xFFE8BA5C))
                    .bg(rgba(0x100C2220))
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_size(px(type_scale::MICRO))
                    .line_height(relative(1.0))
                    .text_color(rgb(0xFFE8BA))
                    .child(platform.short()),
            );
        }
        if let Some(text) = meta_text {
            if let Some(platform) = meta_platform {
                meta_row = meta_row.child(
                    div()
                        .text_size(px(type_scale::META))
                        .line_height(relative(1.0))
                        .font_family(FONT_MONO)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(rgba(0xFFE8BA99))
                        .child(platform_upper(platform)),
                );
            }
            meta_row = meta_row.child(
                div()
                    .text_size(px(type_scale::META))
                    .line_height(relative(1.1))
                    .font_family(FONT_SANS)
                    .text_color(rgba(0xF8F1E4C4))
                    .child(text),
            );
        }

        let mut primary = div()
            .id("home-primary")
            .flex()
            .items_center()
            .gap(px(11.0))
            .h(px(46.0))
            .px(px(18.0))
            .rounded_full()
            .bg(rgb(HERO_CREAM))
            .text_color(rgb(0x1A1511))
            .cursor_pointer()
            .shadow(vec![
                BoxShadow::new(px(0.0), px(10.0), Hsla::from(rgba(0x00000066)))
                    .blur_radius(px(22.0)),
            ])
            .hover(|style| style.bg(rgb(0xFFFFFF)))
            .active(|style| style.opacity(0.86))
            .child(
                div()
                    .text_size(px(type_scale::TITLE))
                    .line_height(relative(1.0))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::BOLD)
                    .child(if featured.is_some() {
                        lang.t("Resume")
                    } else {
                        lang.t("Open ROM")
                    }),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(25.0))
                    .rounded_full()
                    .bg(rgb(HERO_ORANGE))
                    .child(icon_c(icons::CHEVRON_RIGHT, 14.0, rgb(0x1A0D08))),
            );
        primary = if let Some(path) = featured.as_ref().map(|entry| entry.path.clone()) {
            primary.on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                this.open_rom(path.clone(), window, cx)
            }))
        } else {
            primary.on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                this.open_browser(BrowserMode::OpenRom, cx)
            }))
        };

        let mut actions = div().flex().items_center().gap(px(10.0)).child(primary);
        if featured.is_none() {
            actions = actions.child(
                div()
                    .id("home-add-folder")
                    .flex()
                    .items_center()
                    .gap(px(7.0))
                    .h(px(46.0))
                    .px(px(16.0))
                    .rounded_full()
                    .border_1()
                    .border_color(rgba(0xF8F1E447))
                    .bg(rgba(0x0B091C66))
                    .text_color(rgb(HERO_CREAM))
                    .cursor_pointer()
                    .hover(|style| style.bg(rgba(0x0B091CB3)))
                    .active(|style| style.opacity(0.84))
                    .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                        this.open_browser(BrowserMode::AddFolder, cx)
                    }))
                    .child(icon_c(icons::FOLDER, 15.0, rgb(HERO_CREAM)))
                    .child(
                        div()
                            .text_size(px(type_scale::BODY))
                            .line_height(relative(1.0))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::SEMIBOLD)
                            .child(lang.t("Add a folder")),
                    ),
            );
        }

        hero = hero.child(
            div()
                .absolute()
                .inset_0()
                .flex()
                .flex_col()
                .justify_between()
                .px(px(hero_pad))
                .pt(px((hero_pad * 0.9).max(22.0)))
                .pb(px((hero_pad * 0.85).max(22.0)))
                .child(
                    div()
                        .flex()
                        .flex_col()
                        .items_start()
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .gap(px(8.0))
                                .child(
                                    div()
                                        .size(px(6.0))
                                        .rounded_full()
                                        .bg(rgb(HERO_ORANGE))
                                        .flex_none(),
                                )
                                .child(
                                    div()
                                        .text_size(px(type_scale::DETAIL))
                                        .line_height(relative(1.0))
                                        .font_family(FONT_SANS)
                                        .font_weight(FontWeight::MEDIUM)
                                        .text_color(rgb(HERO_CREAM))
                                        .child(kicker),
                                ),
                        )
                        .child(title_el)
                        .child(meta_row),
                )
                .child(actions),
        );

        // ---- Shelf header. ----
        let shelf_head = div()
            .flex()
            .items_center()
            .justify_between()
            .h(px(42.0))
            .flex_none()
            .px(px(10.0))
            .pb(px(10.0))
            .border_b_1()
            .border_color(rgb(theme.border))
            .child(
                div()
                    .text_size(px(20.0))
                    .line_height(relative(1.1))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::BOLD)
                    .text_color(rgb(theme.text))
                    .child(lang.t("Library")),
            )
            .child(
                div()
                    .id("home-view-library")
                    .group("home-view-link")
                    .flex()
                    .items_center()
                    .gap(px(5.0))
                    .h(px(32.0))
                    .px(px(8.0))
                    .rounded(px(8.0))
                    .cursor_pointer()
                    .text_color(rgb(theme.text_muted))
                    .hover(move |style| {
                        style
                            .bg(rgb(theme.surface_hover))
                            .text_color(rgb(theme.text))
                    })
                    .on_click(cx.listener(|this, _: &ClickEvent, window, cx| {
                        this.go_page(Page::Library, window, cx)
                    }))
                    .child(
                        div()
                            .font_family(FONT_MONO)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_size(px(type_scale::MICRO))
                            .line_height(relative(1.0))
                            .child(format!("{:02}", library.len().max(shelf_items.len()))),
                    )
                    .child(
                        div()
                            .font_family(FONT_MONO)
                            .text_size(px(type_scale::MICRO))
                            .line_height(relative(1.0))
                            .text_color(rgb(theme.text_muted))
                            .group_hover("home-view-link", move |style| {
                                style.text_color(rgb(theme.text))
                            })
                            .child("GAMES"),
                    )
                    .child(icon_c(icons::CHEVRON_RIGHT, 13.0, rgb(theme.text_faint))),
            );

        // ---- Shelf rows. ----
        let mut shelf = div()
            .flex()
            .flex_col()
            .w(px(shelf_w))
            .h(px(hero_h))
            .flex_none()
            .pt(px(2.0))
            .child(shelf_head);

        if shelf_items.is_empty() {
            shelf = shelf.child(
                div()
                    .flex()
                    .flex_col()
                    .justify_center()
                    .flex_1()
                    .min_h(px(0.0))
                    .px(px(10.0))
                    .py(px(18.0))
                    .gap(px(7.0))
                    .child(
                        div()
                            .text_size(px(type_scale::LEAD))
                            .line_height(relative(1.3))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(rgb(theme.text))
                            .child(lang.t("Your recent games will appear here")),
                    )
                    .child(
                        div()
                            .text_size(px(type_scale::DETAIL))
                            .line_height(relative(1.55))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(lang.t(
                                "Open a ROM to start your first session. Miyu remembers the last few games you played.",
                            )),
                    ),
            );
        } else {
            for (index, item) in shelf_items.into_iter().enumerate() {
                let path = item.path.to_path_buf();
                let shown_title = display_title(item.title);
                let title_family = serif_family(&shown_title);
                let cover = cover_plate(item.title, cover_w, cover_h);
                let mut name = div()
                    .w_full()
                    .overflow_hidden()
                    .whitespace_nowrap()
                    .text_ellipsis()
                    .text_color(rgb(theme.text))
                    .child(shown_title);
                name = match title_family {
                    Some(family) if family == FONT_SERIF => name
                        .font_family(family)
                        .font_weight(FontWeight::NORMAL)
                        .text_size(px(row_title))
                        .line_height(relative(1.04)),
                    Some(family) => name
                        .font_family(family)
                        .font_weight(FontWeight::NORMAL)
                        .text_size(px(row_title * 0.76))
                        .line_height(relative(1.08)),
                    None => name
                        .font_family(FONT_SANS)
                        .font_weight(FontWeight::BOLD)
                        .text_size(px(row_title * 0.68))
                        .line_height(relative(1.16)),
                };
                let mut meta = div()
                    .mt(px(8.0))
                    .flex()
                    .items_center()
                    .gap(px(7.0))
                    .w_full()
                    .min_w(px(0.0))
                    .overflow_hidden()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .h(px(22.0))
                            .px(px(6.0))
                            .flex_none()
                            .rounded(px(4.0))
                            .border_1()
                            .border_color(rgb(theme.border_strong))
                            .font_family(FONT_MONO)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_size(px(type_scale::MICRO))
                            .line_height(relative(1.0))
                            .text_color(rgb(theme.text_muted))
                            .child(item.platform.short()),
                    );
                if show_platform_long {
                    meta = meta.child(
                        div()
                            .flex_none()
                            .font_family(FONT_MONO)
                            .text_size(px(type_scale::MICRO))
                            .line_height(relative(1.0))
                            // Muted, not faint: faint on the translucent hover
                            // wash drops below 4.5:1 in both themes.
                            .text_color(rgb(theme.text_muted))
                            .child(platform_upper(item.platform)),
                    );
                }
                meta = meta
                    .child(
                        div()
                            .size(px(3.0))
                            .rounded_full()
                            .bg(rgb(theme.text_faint).opacity(0.65))
                            .flex_none(),
                    )
                    .child(
                        div()
                            .min_w(px(0.0))
                            .overflow_hidden()
                            .whitespace_nowrap()
                            .text_ellipsis()
                            .font_family(FONT_MONO)
                            .text_size(px(type_scale::CAPTION))
                            .line_height(relative(1.0))
                            .text_color(rgb(theme.text_muted))
                            .child(item.meta),
                    );

                let row = div()
                    .id(("home-shelf-row", index))
                    .flex()
                    .items_center()
                    .gap(px(row_gap))
                    .h(px(row_h))
                    .flex_none()
                    .px(px(10.0))
                    .border_b_1()
                    .border_color(rgb(theme.border))
                    .cursor_pointer()
                    .hover(move |style| {
                        style.bg(rgb(theme.surface_hover).opacity(SHELF_ROW_HOVER_ALPHA))
                    })
                    .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                        this.open_rom(path.clone(), window, cx)
                    }))
                    .child(cover)
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .flex_1()
                            .min_w(px(0.0))
                            .child(name)
                            .child(meta),
                    )
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .size(px(play_size))
                            .flex_none()
                            .rounded_full()
                            .border_1()
                            .border_color(rgb(theme.border_strong))
                            .text_color(rgb(theme.text))
                            .hover(move |style| {
                                style
                                    .bg(rgb(theme.primary))
                                    .text_color(rgb(theme.primary_text))
                            })
                            .child(icon_c(
                                icons::PLAY,
                                if play_size < 30.0 { 11.0 } else { 12.0 },
                                rgb(theme.text),
                            )),
                    );
                shelf = shelf.child(row);
            }
        }

        // ---- Quiet add row, pinned to the shelf foot. ----
        let mut add_row = div()
            .mt_auto()
            .flex()
            .items_center()
            .gap(px(6.0))
            .h(px(60.0))
            .flex_none()
            .px(px(6.0))
            .pt(px(11.0))
            .border_t_1()
            .border_color(rgb(theme.border));
        // The "Open a ROM" target and the nested "Add a folder" link are
        // siblings: GPUI click events bubble, so nesting the link inside a
        // clickable row made the row's OpenRom handler run after AddFolder and
        // overwrite the browser mode. Keep them separate click targets.
        let mut open_area = div()
            .id("home-add-rom")
            .flex()
            .items_center()
            .gap(px(11.0))
            .flex_1()
            .min_w(px(0.0))
            .h(px(42.0))
            .px(px(4.0))
            .rounded(px(10.0))
            .cursor_pointer()
            .hover(move |style| style.bg(rgb(theme.surface_hover).opacity(SHELF_ROW_HOVER_ALPHA)))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                this.open_browser(BrowserMode::OpenRom, cx)
            }))
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(31.0))
                    .flex_none()
                    .rounded_full()
                    .bg(rgb(theme.primary))
                    .child(icon_c(icons::PLUS, 14.0, rgb(theme.primary_text))),
            )
            .child(
                div()
                    .flex()
                    .flex_col()
                    .flex_1()
                    .min_w(px(0.0))
                    .gap(px(2.0))
                    .child(
                        div()
                            .text_size(px(type_scale::BODY))
                            .line_height(relative(1.2))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(rgb(theme.text))
                            .child(lang.t("Open a ROM")),
                    )
                    .child(
                        div()
                            .w_full()
                            .overflow_hidden()
                            .whitespace_nowrap()
                            .text_ellipsis()
                            .text_size(px(type_scale::META))
                            .line_height(relative(1.3))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(lang.t("Add a folder of ROMs to build your collection.")),
                    ),
            );
        if shelf_w >= 370.0 {
            open_area = open_area.child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .h(px(22.0))
                    .px(px(7.0))
                    .flex_none()
                    .rounded(px(5.0))
                    .border_1()
                    .border_color(rgb(theme.border))
                    .bg(rgb(theme.surface_raised))
                    .font_family(FONT_MONO)
                    .text_size(px(type_scale::MICRO))
                    .line_height(relative(1.0))
                    .text_color(rgb(theme.text_muted))
                    .child("Ctrl O"),
            );
        }
        add_row = add_row.child(open_area).child(
            div()
                .id("home-add-folder-link")
                .flex()
                .items_center()
                .gap(px(4.0))
                .h(px(32.0))
                .px(px(6.0))
                .flex_none()
                .rounded(px(8.0))
                .cursor_pointer()
                .text_color(rgb(theme.text_muted))
                .hover(move |style| {
                    style
                        .bg(rgb(theme.surface_hover))
                        .text_color(rgb(theme.text))
                })
                .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                    this.open_browser(BrowserMode::AddFolder, cx)
                }))
                .child(
                    div()
                        .font_family(FONT_SANS)
                        .font_weight(FontWeight::MEDIUM)
                        .text_size(px(type_scale::META))
                        .line_height(relative(1.0))
                        .child(lang.t("Add a folder")),
                )
                .child(icon_c(icons::CHEVRON_RIGHT, 12.0, rgb(theme.text_faint))),
        );
        shelf = shelf.child(add_row);

        // ---- Key-hint footer. ----
        let keycap = |label: &'static str| {
            div()
                .flex()
                .items_center()
                .justify_center()
                .h(px(21.0))
                .min_w(px(24.0))
                .px(px(6.0))
                .rounded(px(5.0))
                .border_1()
                .border_color(rgb(theme.border_strong))
                .bg(rgb(theme.surface_raised).opacity(KEYCAP_BG_ALPHA))
                .font_family(FONT_MONO)
                .font_weight(FontWeight::MEDIUM)
                .text_size(px(type_scale::MICRO))
                .line_height(relative(1.0))
                .text_color(rgb(theme.text_muted))
                .child(label)
        };
        let hint = |key: &'static str, label: &'static str| {
            div()
                .flex()
                .items_center()
                .gap(px(6.0))
                .child(keycap(key))
                .child(
                    div()
                        .text_size(px(type_scale::META))
                        .line_height(relative(1.0))
                        .font_family(FONT_SANS)
                        .text_color(rgb(theme.text_muted))
                        .child(label),
                )
        };
        let footer = div()
            .flex()
            .items_center()
            .justify_between()
            .h(px(HOME_FOOTER_H))
            .flex_none()
            .mt_auto()
            .border_t_1()
            .border_color(rgb(theme.border))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(20.0))
                    .child(hint("Space", lang.t("Pause")))
                    .child(hint("Tab", lang.t("Fast-forward")))
                    .when(vp_w >= 1160.0, |this| {
                        this.child(hint("F5", lang.t("Save slot 1")))
                            .child(hint("F9", lang.t("Load slot 1")))
                    }),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(7.0))
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::MEDIUM)
                    .text_size(px(type_scale::MICRO))
                    .line_height(relative(1.0))
                    .text_color(rgb(theme.text_faint))
                    .child(
                        div()
                            .size(px(5.0))
                            .rounded_full()
                            .bg(rgb(if self.core_info.is_ok() {
                                theme.success
                            } else {
                                theme.warning
                            }))
                            .flex_none(),
                    )
                    .child(format!("{} · ABI 1", lang.t("Core ready"))),
            );

        let mut content = div()
            .flex()
            .flex_col()
            .flex_1()
            .min_h(px(0.0))
            .w_full()
            .h_full()
            .px(px(pad_x));

        if let Some(error_el) = error_el {
            content = content.child(div().pt(px(2.0)).child(error_el));
        }

        content
            .child(
                div()
                    .flex()
                    .flex_row()
                    .flex_none()
                    .gap(px(gap))
                    .h(px(hero_h))
                    .mt(px(if has_error { 0.0 } else { 2.0 }))
                    .child(hero)
                    .child(shelf),
            )
            .child(footer)
            .child(div().h(px(MAIN_PAD_BOTTOM)))
    }
}

fn cover_plate(title: &str, w: f32, h: f32) -> Div {
    let label = cover_label(title);
    let (_, variant) = plate_style(title);
    let palette = poster_palette(title);
    let family = serif_family(&label);
    let italic = uses_latin_serif(&label) && !contains_ignore_ascii_case(&label, "KORO");
    let font_size = {
        let base = (h * 0.255).clamp(15.0, 26.0);
        if label.chars().count() > 9 {
            base * 0.62
        } else if label.chars().count() > 6 {
            base * 0.72
        } else if label.chars().count() > 4 {
            base * 0.86
        } else {
            base
        }
    };

    let mut plate = div()
        .relative()
        .w(px(w))
        .h(px(h))
        .flex_none()
        .rounded(px(COVER_RADIUS))
        .overflow_hidden()
        .bg(rgb(palette.bg))
        .shadow(vec![
            BoxShadow::new(px(0.0), px(12.0), Hsla::from(rgba(0x00000050))).blur_radius(px(20.0)),
            BoxShadow::new(px(0.0), px(0.0), Hsla::from(rgba(0x1815131A))).blur_radius(px(0.5)),
        ]);

    match variant {
        0 => {
            plate = plate
                .child(
                    div()
                        .absolute()
                        .top(px(h * 0.10))
                        .right(px(w * 0.10))
                        .size(px(h * 0.46))
                        .rounded_full()
                        .bg(rgb(palette.shape)),
                )
                .child(
                    div()
                        .absolute()
                        .top(px(h * 0.24))
                        .right(px(w * 0.20))
                        .size(px(h * 0.20))
                        .rounded_full()
                        .border_2()
                        .border_color(rgb(palette.accent).opacity(0.8)),
                )
                .child(
                    div()
                        .absolute()
                        .bottom(px(h * 0.18))
                        .left(px(w * 0.08))
                        .w(px(w * 0.84))
                        .h(px(h * 0.24))
                        .rounded_full()
                        .bg(rgb(palette.dark)),
                );
        }
        1 => {
            plate = plate
                .child(
                    div()
                        .absolute()
                        .top(px(h * 0.10))
                        .left(px(w * 0.13))
                        .size(px(h * 0.20))
                        .rounded(px(h * 0.05))
                        .bg(rgb(palette.accent)),
                )
                .child(
                    div()
                        .absolute()
                        .bottom(px(h * 0.15))
                        .right(px(w * 0.12))
                        .size(px(h * 0.44))
                        .rounded_full()
                        .bg(rgb(palette.shape)),
                )
                .child(
                    div()
                        .absolute()
                        .bottom(px(h * 0.27))
                        .left(px(w * 0.14))
                        .w(px(w * 0.38))
                        .h(px(h * 0.045))
                        .rounded_full()
                        .bg(rgb(palette.accent)),
                );
        }
        _ => {
            plate = plate
                .child(
                    div()
                        .absolute()
                        .top(px(h * 0.11))
                        .left(px(w * 0.20))
                        .size(px(h * 0.48))
                        .rounded(px(h * 0.14))
                        .bg(rgb(palette.shape)),
                )
                .child(
                    div()
                        .absolute()
                        .bottom(px(h * 0.17))
                        .left(px(w * 0.14))
                        .w(px(w * 0.72))
                        .h(px(h * 0.27))
                        .rounded_full()
                        .bg(rgb(palette.accent)),
                )
                .child(
                    div()
                        .absolute()
                        .bottom(px(h * 0.18))
                        .left(px(w * 0.23))
                        .size(px(h * 0.10))
                        .rounded_full()
                        .bg(rgb(palette.dark)),
                );
        }
    }

    plate = plate.child(
        div()
            .absolute()
            .inset_0()
            .rounded(px(COVER_RADIUS))
            .bg(linear_gradient(
                180.0,
                linear_color_stop(rgba(0x00000000), 0.44),
                linear_color_stop(rgba(0x0A081299), 1.0),
            )),
    );

    let mut title_el = div()
        .absolute()
        .left(px(if w < 70.0 { 7.0 } else { 9.0 }))
        .right(px(if w < 70.0 { 7.0 } else { 9.0 }))
        .bottom(px(if h < 80.0 { 6.0 } else { 8.0 }))
        .overflow_hidden()
        .whitespace_nowrap()
        .text_ellipsis()
        .text_color(rgb(palette.text))
        .child(label);
    title_el = match family {
        Some(FONT_SERIF) => {
            let el = title_el
                .font_family(FONT_SERIF)
                .font_weight(FontWeight::NORMAL)
                .text_size(px(font_size))
                .line_height(relative(0.9));
            if italic { el.italic() } else { el }
        }
        Some(family) => title_el
            .font_family(family)
            .font_weight(FontWeight::NORMAL)
            .text_size(px(font_size * 0.82))
            .line_height(relative(1.05)),
        None => title_el
            .font_family(FONT_SANS)
            .font_weight(FontWeight::BOLD)
            .text_size(px(font_size * 0.68))
            .line_height(relative(1.05)),
    };
    plate.child(title_el)
}

fn hero_abstract(title: &str, w: f32, h: f32) -> Div {
    let palette = poster_palette(title);
    let seed = hash_text(title);
    let variant = (seed % 3) as usize;
    let mut art = div()
        .absolute()
        .inset_0()
        .overflow_hidden()
        .rounded(px(HERO_RADIUS))
        .bg(rgb(palette.bg));
    match variant {
        0 => {
            art = art
                .child(
                    div()
                        .absolute()
                        .top(px(h * 0.08))
                        .right(px(w * 0.08))
                        .size(px(h * 0.72))
                        .rounded_full()
                        .bg(rgb(palette.shape)),
                )
                .child(
                    div()
                        .absolute()
                        .top(px(h * 0.31))
                        .right(px(w * 0.20))
                        .size(px(h * 0.28))
                        .rounded_full()
                        .border_4()
                        .border_color(rgb(palette.accent).opacity(0.8)),
                )
                .child(
                    div()
                        .absolute()
                        .bottom(px(h * 0.10))
                        .left(px(w * 0.06))
                        .w(px(w * 0.88))
                        .h(px(h * 0.26))
                        .rounded_full()
                        .bg(rgb(palette.dark)),
                );
        }
        1 => {
            art = art
                .child(
                    div()
                        .absolute()
                        .bottom(px(h * 0.10))
                        .right(px(w * 0.10))
                        .size(px(h * 0.58))
                        .rounded_full()
                        .bg(rgb(palette.shape)),
                )
                .child(
                    div()
                        .absolute()
                        .top(px(h * 0.10))
                        .left(px(w * 0.20))
                        .w(px(w * 0.20))
                        .h(px(h * 0.055))
                        .rounded_full()
                        .bg(rgb(palette.accent)),
                )
                .child(
                    div()
                        .absolute()
                        .bottom(px(h * 0.16))
                        .left(px(w * 0.26))
                        .w(px(w * 0.34))
                        .h(px(h * 0.055))
                        .rounded_full()
                        .bg(rgb(palette.accent)),
                );
        }
        _ => {
            art = art
                .child(
                    div()
                        .absolute()
                        .top(px(h * 0.10))
                        .left(px(w * 0.48))
                        .size(px(h * 0.58))
                        .rounded(px(h * 0.16))
                        .bg(rgb(palette.shape)),
                )
                .child(
                    div()
                        .absolute()
                        .bottom(px(h * 0.10))
                        .right(px(w * 0.10))
                        .w(px(w * 0.55))
                        .h(px(h * 0.26))
                        .rounded_full()
                        .bg(rgb(palette.accent)),
                )
                .child(
                    div()
                        .absolute()
                        .top(px(h * 0.13))
                        .right(px(w * 0.17))
                        .size(px(h * 0.14))
                        .rounded_full()
                        .bg(rgb(palette.dark)),
                );
        }
    }
    art
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    use crate::library::GameInfo;
    use crate::settings::RecentEntry;
    use crate::theme::{Theme, blend_over, contrast_ratio};

    #[test]
    fn shelf_and_hero_layers_round_themselves_for_gpui() {
        // Same GPUI 0.3 limitation as library covers: rounded + overflow_hidden
        // only clips rectangularly. Every full-bleed layer carries the radius,
        // and the decorative shapes are contained inside the rounded poster.
        let source = include_str!("home.rs");
        assert!(source.contains("const COVER_RADIUS: f32 = 10.0;"));
        assert!(source.contains("const HERO_RADIUS: f32 = 24.0;"));
        assert!(source.contains(".rounded(px(COVER_RADIUS))"));
        assert!(source.contains(".rounded(px(HERO_RADIUS))"));
    }

    fn game(title: &str, path: &str) -> GameInfo {
        GameInfo {
            path: PathBuf::from(path),
            title: title.to_string(),
            rom_title: title.to_string(),
            platform: Platform::Gba,
            size: 8 * 1024 * 1024,
            game_code: None,
        }
    }

    fn recent(title: &str, path: &str, last_played: u64) -> RecentEntry {
        RecentEntry {
            path: PathBuf::from(path),
            title: title.to_string(),
            platform: Platform::Gba,
            last_played,
        }
    }

    #[test]
    fn home_layout_fits_both_reference_viewports_with_and_without_error() {
        for (vp_w, vp_h) in [
            (1320.0, 800.0),
            (1040.0, 660.0),
            (1320.0, 660.0),
            (1920.0, 1080.0),
        ] {
            for has_error in [false, true] {
                let l = home_layout(vp_w, vp_h, has_error, 3);
                let inner_w = vp_w - SIDEBAR_WIDTH - 2.0 * MAIN_PAD_X;
                assert_eq!(l.pad_x, MAIN_PAD_X, "home must share the 40 px content pad");
                assert!(
                    (l.hero_w + l.gap + l.shelf_w - inner_w).abs() < 0.05,
                    "{vp_w}x{vp_h}: hero {} + gap {} + shelf {} != inner {inner_w}",
                    l.hero_w,
                    l.gap,
                    l.shelf_w
                );
                assert!(l.hero_w >= HOME_MIN_HERO_W);
                assert!(l.shelf_w >= HOME_MIN_SHELF_W);
                assert!((l.hero_h - l.hero_w * 0.9).abs() < 0.01);
                assert!(l.hero_h <= l.available_h + 0.01);
                // Whole column (title bar + optional error + poster + footer +
                // bottom pad) fits inside the viewport without vertical clipping.
                let error_block = if has_error { HOME_ERROR_BLOCK_H } else { 0.0 };
                let used =
                    TITLEBAR_HEIGHT + error_block + l.hero_h + HOME_FOOTER_H + MAIN_PAD_BOTTOM;
                assert!(
                    used <= vp_h + 0.01,
                    "{vp_w}x{vp_h} error={has_error}: used {used} > viewport {vp_h}"
                );
                // Each shelf row keeps at least 120 px for title/meta text after
                // cover, gap, play circle and row padding.
                let fixed = l.cover_w + l.row_gap + l.play_size + 20.0;
                assert!(
                    fixed + 120.0 <= l.shelf_w + 0.01,
                    "{vp_w}x{vp_h}: row needs {fixed} + 120 px text > shelf {}",
                    l.shelf_w
                );
                assert!((94.0..=148.0).contains(&l.row_h));
                assert!((62.0..=108.0).contains(&l.cover_h));
                assert!(l.play_size >= 28.0);
            }
        }
    }

    #[test]
    fn home_layout_matches_the_reference_geometry() {
        let wide = home_layout(1320.0, 800.0, false, 3);
        assert_eq!(wide.pad_x, 40.0);
        assert_eq!(wide.gap, 34.0);
        assert!((wide.hero_w - 716.72).abs() < 0.02);
        assert!((wide.shelf_w - 405.28).abs() < 0.02);
        assert_eq!(wide.row_h, 148.0);
        assert_eq!(wide.cover_h, 108.0);
        assert_eq!(wide.cover_w, 86.0);
        assert!(!wide.show_platform_long);

        let narrow = home_layout(1040.0, 660.0, false, 3);
        assert_eq!(narrow.pad_x, 40.0);
        assert_eq!(narrow.gap, 24.0);
        assert!((narrow.hero_w - 543.12).abs() < 0.02);
        assert!((narrow.shelf_w - 308.88).abs() < 0.02);
        assert_eq!(narrow.row_title, 24.0);
        assert_eq!(narrow.row_gap, 11.0);
        assert_eq!(narrow.play_size, 28.0);
        assert!(!narrow.show_platform_long);
        // The 1040 layout is the one that previously dropped the left pad to
        // 28 px while the title bar stayed at 40 px.
        assert_eq!(narrow.pad_x, MAIN_PAD_X);

        // An error strip takes vertical room from the poster instead of
        // pushing the footer off-screen.
        let with_error = home_layout(1040.0, 660.0, true, 3);
        assert!(with_error.hero_h < narrow.hero_h);
        assert_eq!(
            with_error.available_h,
            narrow.available_h - HOME_ERROR_BLOCK_H
        );

        // One shelf row gets the full sparse height.
        let sparse = home_layout(1040.0, 660.0, false, 1);
        assert_eq!(sparse.row_h, 148.0);
        assert_eq!(sparse.cover_h, 108.0);
    }

    #[test]
    fn hero_title_shrinks_long_titles_onto_one_line_at_the_minimum_window() {
        let narrow = home_layout(1040.0, 660.0, false, 3);
        let usable = narrow.hero_w - 2.0 * narrow.hero_pad;
        let base = (narrow.hero_w * 0.195).clamp(84.0, 160.0);
        // Short names keep the full monumental size.
        assert_eq!(
            hero_title_size(narrow.hero_w, narrow.hero_pad, true, 4),
            base
        );
        // Up to 28 serif characters stay on one line at the minimum window; the
        // old 52 px floor ellipsized anything past ~18 characters.
        for chars in [8usize, 12, 18, 24, 28] {
            let size = hero_title_size(narrow.hero_w, narrow.hero_pad, true, chars);
            assert!(size >= HERO_TITLE_MIN_SERIF);
            let estimate = chars as f32 * 0.54 * size;
            assert!(
                estimate <= usable + 0.1,
                "serif {chars} chars at {size:.2} px needs {estimate:.1} > {usable:.1}"
            );
        }
        // CJK/sans titles are estimated at 1 em per glyph; up to 20 fit.
        for chars in [4usize, 8, 12, 20] {
            let size = hero_title_size(narrow.hero_w, narrow.hero_pad, false, chars);
            assert!(size >= HERO_TITLE_MIN_SANS);
            let estimate = chars as f32 * size;
            assert!(
                estimate <= usable + 0.1,
                "sans {chars} chars at {size:.2} px needs {estimate:.1} > {usable:.1}"
            );
        }
        // At 1320 the 12-character POKEMON FIRE title still fills the poster.
        let wide = home_layout(1320.0, 800.0, false, 3);
        let size = hero_title_size(wide.hero_w, wide.hero_pad, true, 12);
        assert!(
            size > 90.0,
            "POKEMON FIRE should stay monumental, got {size}"
        );
        assert!(12.0 * 0.54 * size <= wide.hero_w - 2.0 * wide.hero_pad + 0.1);
    }

    #[test]
    fn plate_style_is_stable_and_only_pokemon_titles_get_the_fire_palette() {
        assert_eq!(plate_style("KORO"), (0, 0));
        assert_eq!(plate_style("koro"), (0, 0));
        assert_eq!(plate_style("Balatro"), (1, 1));
        assert_eq!(plate_style("POKEMON FIRE"), (2, 2));
        assert_eq!(plate_style("Pokemon FireRed"), (2, 2));
        // A non-Pokémon title containing FIRE falls through to its own hash
        // palette; old code forced both to the Pokémon blue/orange palette.
        assert_eq!(plate_style("Fire Emblem"), (1, 1));
        assert_eq!(plate_style("FIRE EMBLEM"), (3, 0));
        assert_ne!(plate_style("Fire Emblem").0, 2);
        assert_ne!(plate_style("FIRE EMBLEM").0, 2);
        // Derived from the title alone: the same title always gets the same
        // palette + composition, so reordering the shelf never repaints it.
        let first = plate_style("The Legend of Zelda");
        for _ in 0..4 {
            assert_eq!(plate_style("The Legend of Zelda"), first);
        }
        assert_eq!(first, (2, 2));
    }

    #[test]
    fn pick_library_shelf_never_duplicates_a_recent_game_in_a_filler_slot() {
        // Two recents + one open shelf slot: the filler must skip BOTH recent
        // games. Truncating the exclusion set to `limit` (= 1) picked KORO again.
        let library = vec![
            game("KORO", r"C:\roms\Koro.gbc"),
            game("POKEMON FIRE", r"C:\roms\Pokemon-Fire.gba"),
            game("Zelda", r"C:\roms\Zelda.gba"),
            game("Alpha", r"C:\roms\Alpha.gba"),
        ];
        let recents = vec![
            recent("POKEMON FIRE", r"C:\roms\Pokemon-Fire.gba", 200),
            recent("KORO", r"C:\roms\Koro.gbc", 100),
        ];
        let picked = pick_library_shelf(&library, &recents, 1);
        let titles: Vec<&str> = picked.iter().map(|g| g.title.as_str()).collect();
        assert_eq!(titles, vec!["Alpha"]);
        assert!(!titles.contains(&"KORO"));
        assert!(!titles.contains(&"POKEMON FIRE"));

        // Same shape, but the recent paths differ in case/separators from the
        // scanned library entries: the normalized fallback pass must exclude
        // both recents too (no duplicate filler).
        let fuzzy_recents = vec![
            recent("POKEMON FIRE", r"c:/roms/pokemon-fire.gba", 200),
            recent("KORO", r"c:/roms/koro.gbc", 100),
        ];
        let picked = pick_library_shelf(&library, &fuzzy_recents, 1);
        let titles: Vec<&str> = picked.iter().map(|g| g.title.as_str()).collect();
        assert_eq!(titles, vec!["Alpha"]);
        // With two open slots both non-recent games come back, sorted.
        let picked = pick_library_shelf(&library, &recents, 2);
        let titles: Vec<&str> = picked.iter().map(|g| g.title.as_str()).collect();
        assert_eq!(titles, vec!["Alpha", "Zelda"]);
    }

    #[test]
    fn pick_library_shelf_skips_recent_games_and_keeps_top_titles_in_order() {
        let library = vec![
            game("Zelda", r"C:\roms\Zelda.gba"),
            game("alpha", r"C:\roms\alpha.gba"),
            game("Mario", r"C:\roms\Mario.gba"),
            game("Beta", r"C:\roms\Beta.gba"),
            game("Gamma", r"C:\roms\Gamma.gba"),
        ];
        // The recent entry has different case + separators from the scanned
        // path; normalized matching must still suppress the duplicate.
        let recents = vec![recent("Zelda", r"c:/roms/zelda.gba", 100)];
        let picked = pick_library_shelf(&library, &recents, 2);
        let titles: Vec<&str> = picked.iter().map(|g| g.title.as_str()).collect();
        assert_eq!(titles, vec!["alpha", "Beta"]);
        // No duplicate of a recent game even when the shelf has room.
        let picked = pick_library_shelf(&library, &recents, 3);
        let titles: Vec<&str> = picked.iter().map(|g| g.title.as_str()).collect();
        assert_eq!(titles, vec!["alpha", "Beta", "Gamma"]);
        // Case-insensitive order: alpha < Beta < Gamma < Mario < Zelda.
        let picked = pick_library_shelf(&library, &[], 5);
        let titles: Vec<&str> = picked.iter().map(|g| g.title.as_str()).collect();
        assert_eq!(titles, vec!["alpha", "Beta", "Gamma", "Mario", "Zelda"]);
        assert!(pick_library_shelf(&library, &recents, 0).is_empty());
        // Exact-equality fast path: same path string as the scanned library.
        let exact = vec![recent("Alpha", r"C:\roms\alpha.gba", 1)];
        let picked = pick_library_shelf(&library, &exact, 2);
        let titles: Vec<&str> = picked.iter().map(|g| g.title.as_str()).collect();
        assert_eq!(titles, vec!["Beta", "Gamma"]);
    }

    #[test]
    fn shelf_hover_wash_and_keycap_bed_keep_small_text_wcag_aa() {
        for theme in [Theme::dark(), Theme::light()] {
            let row_hover = blend_over(theme.surface_hover, theme.bg, SHELF_ROW_HOVER_ALPHA);
            for (name, fg) in [("text", theme.text), ("muted meta", theme.text_muted)] {
                let ratio = contrast_ratio(fg, row_hover);
                assert!(
                    ratio >= 4.5,
                    "dark={} {name} on hovered shelf row has contrast {ratio:.2}",
                    theme.dark
                );
            }
            // Footer keycaps sit on surface_raised at 50% over the canvas.
            let keycap = blend_over(theme.surface_raised, theme.bg, KEYCAP_BG_ALPHA);
            let ratio = contrast_ratio(theme.text_muted, keycap);
            assert!(
                ratio >= 4.5,
                "dark={} keycap label has contrast {ratio:.2}",
                theme.dark
            );
            // The hovered "view library" link switches its GAMES label to
            // full text color on a solid surface_hover wash.
            let ratio = contrast_ratio(theme.text, theme.surface_hover);
            assert!(ratio >= 4.5, "link label on hover has contrast {ratio:.2}");
        }
    }
}
