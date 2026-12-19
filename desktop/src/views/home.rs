// SPDX-License-Identifier: MPL-2.0
//! Home: a game-first editorial shelf.
//!
//! The latest played game becomes a full-bleed poster with one clear Resume
//! action; the rest of the library is a quiet index on the right. There are no
//! marketing cards or feature strips here. With nothing played yet, the same
//! poster becomes the first-run invitation.

use std::path::PathBuf;

use gpui::prelude::*;
use gpui::{
    AnyElement, BoxShadow, ClickEvent, Context, Div, FontWeight, Hsla, IntoElement, ObjectFit,
    ParentElement, Styled, Window, div, img, linear_color_stop, linear_gradient, px, relative, rgb,
    rgba,
};

use super::rel_time;
use crate::app::{AppView, MAIN_PAD_BOTTOM, Page, SIDEBAR_WIDTH, TITLEBAR_HEIGHT};
use crate::browser::BrowserMode;
use crate::icons::{self, icon_c};
use crate::library::{GameInfo, Platform, format_size};
use crate::settings::RecentEntry;
use crate::theme::{FONT_MONO, FONT_SANS, FONT_SERIF};

const HERO_CREAM: u32 = 0xFBF4E5;
const HERO_ORANGE: u32 = 0xFF7A4B;

#[derive(Clone)]
struct ShelfItem {
    path: PathBuf,
    title: String,
    platform: Platform,
    meta: String,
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
    title.to_ascii_uppercase().contains("KORO")
}

/// ROM headers and file stems sometimes arrive as lowercase slugs. Present
/// them as shelf titles rather than raw filenames.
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

/// Short label for the typographic cover plate; the full title stays in the
/// row beside it, so the plate never has to truncate mid-word.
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

impl AppView {
    pub(crate) fn render_home(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let theme = self.theme();
        let lang = self.lang;
        let recent = self.recent.clone();
        let library = self.library.clone();
        let error = self.error.clone();

        let vp = window.viewport_size();
        let vp_w = f32::from(vp.width);
        let vp_h = f32::from(vp.height);
        let pad_x = if vp_w < 1160.0 { 28.0 } else { 40.0 };
        let inner_w = (vp_w - SIDEBAR_WIDTH - 2.0 * pad_x).max(320.0);
        let footer_h = 42.0;
        let error_h = if error.is_some() { 50.0 } else { 0.0 };
        let gap = if inner_w < 1000.0 {
            24.0
        } else if inner_w < 1300.0 {
            34.0
        } else {
            38.0
        };
        let available_h =
            (vp_h - TITLEBAR_HEIGHT - MAIN_PAD_BOTTOM - footer_h - error_h - 18.0).max(340.0);
        let max_hero_w = (inner_w - gap - 296.0).max(340.0);
        let target_h = available_h.min(760.0);
        let hero_w = (target_h * 160.0 / 144.0)
            .min(max_hero_w)
            .min(inner_w * 0.62)
            .max(340.0);
        let hero_h = hero_w * 0.9;
        let shelf_w = (inner_w - gap - hero_w).max(248.0);
        let row_title = if shelf_w < 360.0 {
            24.0
        } else if shelf_w < 460.0 {
            27.0
        } else {
            30.0
        };
        let hero_pad = (hero_w * 0.047).clamp(22.0, 40.0);

        // ---- Shelf items: recent games first, then the rest of the library. ----
        let mut shelf_items: Vec<ShelfItem> = Vec::new();
        let mut used_paths: Vec<PathBuf> = Vec::new();
        for entry in recent.iter().take(3) {
            used_paths.push(entry.path.clone());
            shelf_items.push(ShelfItem {
                path: entry.path.clone(),
                title: entry.title.clone(),
                platform: entry.platform,
                meta: rel_time(lang, entry.last_played),
            });
        }
        if shelf_items.len() < 3 {
            let mut rest: Vec<&GameInfo> = library
                .iter()
                .filter(|game| !used_paths.contains(&game.path))
                .collect();
            rest.sort_by_key(|game| game.title.to_lowercase());
            for game in rest.into_iter().take(3 - shelf_items.len()) {
                shelf_items.push(ShelfItem {
                    path: game.path.clone(),
                    title: game.title.clone(),
                    platform: game.platform,
                    meta: format_size(game.size),
                });
            }
        }

        let featured: Option<RecentEntry> = recent.first().cloned();
        let title_is_ascii = featured
            .as_ref()
            .is_some_and(|entry| entry.title.is_ascii());
        let (kicker, hero_title, meta_platform, meta_text) = match &featured {
            Some(entry) => (
                format!("{} · SAVE 01", lang.t("Continue playing")),
                display_title(&entry.title),
                Some(entry.platform),
                Some(rel_time(lang, entry.last_played)),
            ),
            None => (
                lang.t("NEW SESSION").to_string(),
                "Miyu".to_string(),
                None,
                Some(lang.t("Choose a ROM and press start").to_string()),
            ),
        };
        let hero_ascii = featured.is_none() || hero_title.is_ascii();
        let base_title_size = (hero_w * 0.195).clamp(84.0, 160.0);
        let usable_title_w = (hero_w - 2.0 * hero_pad).max(160.0);
        let title_chars = hero_title.chars().count().max(1) as f32;
        // Keep short game names monumental, but fit long titles (e.g. POKEMON
        // FIRE, or six-character CJK names) on a single confident line.
        let hero_title_size = if hero_ascii {
            base_title_size
                .min(usable_title_w / (title_chars * 0.54))
                .max(52.0)
        } else {
            (base_title_size * 0.58)
                .min(usable_title_w / title_chars)
                .max(38.0)
        };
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
                        .text_size(px(12.0))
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
                        .size(px(26.0))
                        .flex_none()
                        .rounded(px(7.0))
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
            .rounded(px(24.0))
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
                            .object_fit(ObjectFit::Cover),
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
            .child(div().absolute().inset_0().bg(linear_gradient(
                90.0,
                linear_color_stop(rgba(0x0B091CB3), 0.0),
                linear_color_stop(rgba(0x0B091C00), 1.0),
            )))
            .child(
                div()
                    .absolute()
                    .bottom_0()
                    .left_0()
                    .right_0()
                    .h(px(hero_h * 0.24))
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
        title_el = if title_is_ascii || featured.is_none() {
            title_el
                .font_family(FONT_SERIF)
                .italic()
                .font_weight(FontWeight::NORMAL)
                .text_size(px(hero_title_size))
                .line_height(relative(0.82))
        } else {
            title_el
                .font_family(FONT_SANS)
                .font_weight(FontWeight::BOLD)
                .text_size(px(hero_title_size))
                .line_height(relative(1.02))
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
                    .h(px(21.0))
                    .px(px(6.0))
                    .rounded(px(4.0))
                    .border_1()
                    .border_color(rgba(0xFFE8BA5C))
                    .bg(rgba(0x100C2220))
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_size(px(8.5))
                    .line_height(relative(1.0))
                    .text_color(rgb(0xFFE8BA))
                    .child(platform.short()),
            );
        }
        if let Some(text) = meta_text {
            let platform_name = meta_platform.map(|p| p.long());
            if let Some(name) = platform_name {
                meta_row = meta_row.child(
                    div()
                        .text_size(px(11.0))
                        .line_height(relative(1.0))
                        .font_family(FONT_MONO)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(rgba(0xFFE8BA99))
                        .child(name.to_uppercase()),
                );
            }
            meta_row = meta_row.child(
                div()
                    .text_size(px(11.5))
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
                    .text_size(px(13.5))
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
        primary = if let Some(entry) = featured.clone() {
            primary.on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                this.open_rom(entry.path.clone(), window, cx)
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
                            .text_size(px(13.0))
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
                                        .text_size(px(12.0))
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
                    .flex()
                    .items_center()
                    .gap(px(5.0))
                    .h(px(28.0))
                    .px(px(5.0))
                    .rounded(px(7.0))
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
                            .text_size(px(9.0))
                            .line_height(relative(1.0))
                            .child(format!("{:02}", library.len().max(shelf_items.len()))),
                    )
                    .child(
                        div()
                            .font_family(FONT_MONO)
                            .text_size(px(8.5))
                            .line_height(relative(1.0))
                            .text_color(rgb(theme.text_faint))
                            .child("GAMES"),
                    )
                    .child(icon_c(icons::CHEVRON_RIGHT, 13.0, rgb(theme.text_faint))),
            );

        // ---- Shelf rows. ----
        let row_count = shelf_items.len().max(1);
        let rows_budget = (hero_h - 42.0 - 60.0).max(120.0);
        let row_h = (rows_budget / row_count as f32).clamp(94.0, 148.0);
        let cover_h = (row_h - 26.0).clamp(62.0, 108.0);
        let cover_w = (cover_h * 0.8).round();
        let show_platform_long = shelf_w >= 440.0;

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
                            .text_size(px(15.0))
                            .line_height(relative(1.3))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(rgb(theme.text))
                            .child(lang.t("Your recent games will appear here")),
                    )
                    .child(
                        div()
                            .text_size(px(12.0))
                            .line_height(relative(1.55))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(lang.t(
                                "Open a ROM to start your first session. Miyu remembers the last few games you played.",
                            )),
                    ),
            );
        } else {
            for (index, item) in shelf_items.iter().enumerate() {
                let path = item.path.clone();
                let shown_title = display_title(&item.title);
                let title_ascii = shown_title.is_ascii();
                let cover = cover_plate(&item.title, cover_w, cover_h, index);
                let mut name = div()
                    .w_full()
                    .overflow_hidden()
                    .whitespace_nowrap()
                    .text_ellipsis()
                    .text_color(rgb(theme.text))
                    .child(shown_title);
                name = if title_ascii {
                    name.font_family(FONT_SERIF)
                        .font_weight(FontWeight::NORMAL)
                        .text_size(px(row_title))
                        .line_height(relative(1.04))
                } else {
                    name.font_family(FONT_SANS)
                        .font_weight(FontWeight::BOLD)
                        .text_size(px(row_title * 0.68))
                        .line_height(relative(1.16))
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
                            .h(px(20.0))
                            .px(px(5.0))
                            .flex_none()
                            .rounded(px(4.0))
                            .border_1()
                            .border_color(rgb(theme.border_strong))
                            .font_family(FONT_MONO)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_size(px(8.0))
                            .line_height(relative(1.0))
                            .text_color(rgb(theme.text_muted))
                            .child(item.platform.short()),
                    );
                if show_platform_long && shelf_w >= 440.0 {
                    meta = meta.child(
                        div()
                            .flex_none()
                            .font_family(FONT_MONO)
                            .text_size(px(8.0))
                            .line_height(relative(1.0))
                            .text_color(rgb(theme.text_faint))
                            .child(item.platform.long().to_uppercase()),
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
                            .text_size(px(9.0))
                            .line_height(relative(1.0))
                            .text_color(rgb(theme.text_muted))
                            .child(item.meta.clone()),
                    );

                let play_size = if shelf_w < 340.0 { 28.0 } else { 32.0 };
                let row = div()
                    .id(("home-shelf-row", index))
                    .flex()
                    .items_center()
                    .gap(px(if shelf_w < 360.0 { 11.0 } else { 15.0 }))
                    .h(px(row_h))
                    .flex_none()
                    .px(px(10.0))
                    .border_b_1()
                    .border_color(rgb(theme.border))
                    .cursor_pointer()
                    .hover(move |style| style.bg(rgb(theme.surface_hover).opacity(0.54)))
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
            .id("home-add-rom")
            .mt_auto()
            .flex()
            .items_center()
            .gap(px(11.0))
            .h(px(60.0))
            .flex_none()
            .px(px(10.0))
            .pt(px(11.0))
            .border_t_1()
            .border_color(rgb(theme.border))
            .cursor_pointer()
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
                            .text_size(px(12.5))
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
                            .text_size(px(10.5))
                            .line_height(relative(1.3))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(lang.t("Add a folder of ROMs to build your collection.")),
                    ),
            );
        if shelf_w >= 370.0 {
            add_row = add_row.child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .h(px(20.0))
                    .px(px(6.0))
                    .flex_none()
                    .rounded(px(5.0))
                    .border_1()
                    .border_color(rgb(theme.border))
                    .bg(rgb(theme.surface_raised))
                    .font_family(FONT_MONO)
                    .text_size(px(8.0))
                    .line_height(relative(1.0))
                    .text_color(rgb(theme.text_muted))
                    .child("Ctrl O"),
            );
        }
        add_row = add_row.child(
            div()
                .id("home-add-folder-link")
                .flex()
                .items_center()
                .gap(px(4.0))
                .h(px(28.0))
                .px(px(5.0))
                .flex_none()
                .rounded(px(7.0))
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
                        .text_size(px(10.5))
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
                .h(px(19.0))
                .min_w(px(22.0))
                .px(px(5.0))
                .rounded(px(5.0))
                .border_1()
                .border_color(rgb(theme.border_strong))
                .bg(rgb(theme.surface_raised).opacity(0.5))
                .font_family(FONT_MONO)
                .font_weight(FontWeight::MEDIUM)
                .text_size(px(8.0))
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
                        .text_size(px(10.5))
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
            .h(px(footer_h))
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
                    .text_size(px(8.5))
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
                    .mt(px(if error_h > 0.0 { 0.0 } else { 2.0 }))
                    .child(hero)
                    .child(shelf),
            )
            .child(footer)
            .child(div().h(px(MAIN_PAD_BOTTOM)))
    }
}

fn cover_plate(title: &str, w: f32, h: f32, index: usize) -> Div {
    let label = cover_label(title);
    let palette = poster_palette(title);
    let upper_title = title.to_ascii_uppercase();
    let variant = if upper_title.contains("KORO") {
        0
    } else if upper_title.contains("BALATRO") {
        1
    } else if upper_title.contains("POK") || upper_title.contains("FIRE") {
        2
    } else {
        ((hash_text(title) as usize) + index) % 3
    };
    let ascii = label.is_ascii();
    let upper = label.to_ascii_uppercase();
    let italic = ascii && !upper.contains("KORO");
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
        .rounded(px(10.0))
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
                        .top(px(-h * 0.12))
                        .right(px(-w * 0.16))
                        .size(px(h * 0.64))
                        .rounded_full()
                        .bg(rgb(palette.shape)),
                )
                .child(
                    div()
                        .absolute()
                        .top(px(h * 0.17))
                        .right(px(w * 0.10))
                        .size(px(h * 0.24))
                        .rounded_full()
                        .border_2()
                        .border_color(rgb(palette.accent).opacity(0.8)),
                )
                .child(
                    div()
                        .absolute()
                        .bottom(px(-h * 0.48))
                        .left(px(-w * 0.22))
                        .w(px(w * 1.55))
                        .h(px(h * 0.82))
                        .rounded_full()
                        .bg(rgb(palette.dark)),
                );
        }
        1 => {
            plate = plate
                .child(
                    div()
                        .absolute()
                        .top(px(h * 0.11))
                        .left(px(w * 0.13))
                        .size(px(h * 0.22))
                        .rounded(px(h * 0.06))
                        .bg(rgb(palette.accent)),
                )
                .child(
                    div()
                        .absolute()
                        .bottom(px(-h * 0.14))
                        .right(px(-w * 0.25))
                        .size(px(h * 0.78))
                        .rounded_full()
                        .bg(rgb(palette.shape)),
                )
                .child(
                    div()
                        .absolute()
                        .bottom(px(h * 0.23))
                        .left(px(w * 0.14))
                        .w(px(w * 0.40))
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
                        .top(px(-h * 0.18))
                        .left(px(w * 0.18))
                        .size(px(h * 0.66))
                        .rounded(px(h * 0.18))
                        .bg(rgb(palette.shape)),
                )
                .child(
                    div()
                        .absolute()
                        .bottom(px(-h * 0.42))
                        .left(px(w * 0.07))
                        .w(px(w * 0.84))
                        .h(px(h * 0.60))
                        .rounded_full()
                        .bg(rgb(palette.accent)),
                )
                .child(
                    div()
                        .absolute()
                        .bottom(px(h * 0.07))
                        .left(px(w * 0.12))
                        .size(px(h * 0.10))
                        .rounded_full()
                        .bg(rgb(palette.dark)),
                );
        }
    }

    plate = plate.child(div().absolute().inset_0().bg(linear_gradient(
        180.0,
        linear_color_stop(rgba(0x00000000), 0.44),
        linear_color_stop(rgba(0x0A081299), 1.0),
    )));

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
    title_el = if ascii {
        let el = title_el
            .font_family(FONT_SERIF)
            .font_weight(FontWeight::NORMAL)
            .text_size(px(font_size))
            .line_height(relative(0.9));
        if italic { el.italic() } else { el }
    } else {
        title_el
            .font_family(FONT_SANS)
            .font_weight(FontWeight::BOLD)
            .text_size(px(font_size * 0.68))
            .line_height(relative(1.05))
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
                        .bottom(px(-h * 0.34))
                        .left(px(-w * 0.14))
                        .w(px(w * 1.4))
                        .h(px(h * 0.62))
                        .rounded_full()
                        .bg(rgb(palette.dark)),
                );
        }
        1 => {
            art = art
                .child(
                    div()
                        .absolute()
                        .bottom(px(-h * 0.12))
                        .right(px(-w * 0.12))
                        .size(px(h * 0.94))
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
                        .top(px(-h * 0.18))
                        .left(px(w * 0.42))
                        .size(px(h * 0.86))
                        .rounded(px(h * 0.22))
                        .bg(rgb(palette.shape)),
                )
                .child(
                    div()
                        .absolute()
                        .bottom(px(-h * 0.38))
                        .right(px(-w * 0.06))
                        .w(px(w * 0.8))
                        .h(px(h * 0.7))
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
