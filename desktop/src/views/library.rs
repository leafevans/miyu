// SPDX-License-Identifier: MPL-2.0
//! Library page: the Pocket Library shelf.
//!
//! Scanned ROM folders become a quiet grid of typographic cartridge plates on
//! warm paper. Every cover is drawn from GPUI primitives with a palette and a
//! composition derived deterministically from the game's title and path, so
//! there is no generic gradient placeholder art anywhere in the shelf.

use std::path::Path;

use gpui::prelude::*;
use gpui::{
    BoxShadow, ClickEvent, Context, Div, FontWeight, Hsla, IntoElement, ParentElement,
    SharedString, Styled, Window, div, px, relative, rgb, rgba,
};

use super::{cover_label, display_title, rel_time_at, same_rom, serif_family, uses_latin_serif};
use crate::app::{AppView, MAIN_PAD_BOTTOM, MAIN_PAD_X, SIDEBAR_WIDTH};
use crate::browser::BrowserMode;
use crate::components::status_dot;
use crate::i18n::{self, Lang};
use crate::icons::{self, icon_c};
use crate::library::{GameInfo, format_size};
use crate::theme::{FONT_MONO, FONT_SANS, FONT_SERIF, Theme, type_scale};

/// Horizontal gap between cover plates.
const GRID_GAP_X: f32 = 24.0;
/// Vertical gap between cover rows.
const GRID_GAP_Y: f32 = 24.0;
/// Portrait ratio of a cover plate (width × 1.25 = height).
const COVER_RATIO: f32 = 1.25;
/// A sparse shelf (one row or less) gets slightly taller plates so the page
/// still reads as composed rather than top-heavy.
const SPARSE_COVER_RATIO: f32 = 1.32;
/// Corner radius of a cover plate. GPUI 0.3 only supports rectangular content
/// masks (rounded overflow does not clip children), so every full-bleed layer
/// of a plate rounds its own corners to this radius.
const COVER_RADIUS: f32 = 14.0;
/// Inset of the platform / game-code tags from the cover's rounded edge.
const COVER_TAG_INSET: f32 = 11.0;

impl AppView {
    pub(crate) fn render_library(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let theme = self.theme();
        let lang = self.lang;
        // Borrow the library + recent list for this render; cloning both per
        // frame copied every path, title and game code just to paint them.
        let library = &self.library;
        let folder_count = self.settings.library_dirs.len();
        let recent = &self.recent;
        // One clock read for all relative-time labels in this frame.
        let now = crate::app::now_unix();
        let vp = window.viewport_size();
        let main_w = (f32::from(vp.width) - SIDEBAR_WIDTH - 2.0 * MAIN_PAD_X).max(320.0);
        let (cols, cover_w, cover_h) = shelf_metrics(main_w);
        let serif_head = i18n::lang_uses_serif(lang);

        // ---- actions -----------------------------------------------------
        let rescan_button = div()
            .id("library-rescan")
            .flex()
            .items_center()
            .gap(px(8.0))
            .h(px(40.0))
            .px(px(16.0))
            .flex_none()
            .rounded_full()
            .bg(rgb(theme.surface_raised))
            .border_1()
            .border_color(rgb(theme.border_strong))
            .text_color(rgb(theme.text))
            .text_size(px(type_scale::BODY))
            .line_height(relative(1.0))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::MEDIUM)
            .cursor_pointer()
            .hover(move |style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .border_color(rgb(theme.border_strong))
            })
            .active(|style| style.opacity(0.86))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.rescan_library(cx)))
            .child(icon_c(icons::REFRESH, 14.0, rgb(theme.text_muted)))
            .child(lang.t("Rescan"));

        let add_button = div()
            .id("library-add-folder")
            .flex()
            .items_center()
            .gap(px(8.0))
            .h(px(40.0))
            .px(px(17.0))
            .flex_none()
            .rounded_full()
            .bg(rgb(theme.primary))
            .text_color(rgb(theme.primary_text))
            .text_size(px(type_scale::BODY))
            .line_height(relative(1.0))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::SEMIBOLD)
            .cursor_pointer()
            .hover(move |style| style.bg(rgb(theme.primary_hover)))
            .active(|style| style.opacity(0.88))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                this.open_browser(BrowserMode::AddFolder, cx)
            }))
            .child(icon_c(icons::PLUS, 15.0, rgb(theme.primary_text)))
            .child(lang.t("Add folder"));

        // ---- editorial masthead ------------------------------------------
        let kicker = div()
            .flex()
            .items_center()
            .gap(px(8.0))
            .child(
                div()
                    .size(px(6.0))
                    .rounded(px(1.5))
                    .bg(rgb(theme.accent))
                    .flex_none(),
            )
            .child(
                div()
                    .text_size(px(type_scale::META))
                    .line_height(relative(1.0))
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(rgb(theme.text_muted))
                    .child("COLLECTION"),
            );

        let heading_size = if serif_head { 58.0 } else { 42.0 };
        let heading_row = div()
            .flex()
            .flex_row()
            .items_end()
            .gap(px(7.0))
            .mt(px(10.0))
            .child(
                div()
                    .text_size(px(heading_size))
                    .line_height(relative(if serif_head { 0.94 } else { 1.08 }))
                    .font_family(i18n::serif_font(lang))
                    .font_weight(if serif_head {
                        FontWeight::NORMAL
                    } else {
                        FontWeight::SEMIBOLD
                    })
                    .text_color(rgb(theme.text))
                    .child(lang.t("Library")),
            )
            .child(
                div()
                    .flex_none()
                    .size(px(if serif_head { 8.0 } else { 7.0 }))
                    .rounded(px(2.0))
                    .bg(rgb(theme.accent))
                    .mb(px(if serif_head { 9.0 } else { 5.0 })),
            );

        let summary_text = if library.is_empty() {
            lang.t("Add a folder of ROMs to build your collection.")
                .to_string()
        } else {
            i18n::library_summary(lang, library.len(), folder_count)
        };
        let legend = div()
            .flex_none()
            .text_size(px(type_scale::CAPTION))
            .line_height(relative(1.0))
            .font_family(FONT_MONO)
            .font_weight(FontWeight::MEDIUM)
            .text_color(rgb(theme.text_faint))
            .child("GB · GBC · GBA · SGB");

        let header = div()
            .flex()
            .flex_col()
            .w_full()
            .flex_none()
            .mb(px(22.0))
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_end()
                    .justify_between()
                    .gap(px(20.0))
                    .w_full()
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .flex_1()
                            .min_w(px(0.0))
                            .child(kicker)
                            .child(heading_row),
                    )
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(8.0))
                            .flex_none()
                            .pb(px(7.0))
                            .child(rescan_button)
                            .child(add_button),
                    ),
            )
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .justify_between()
                    .gap(px(14.0))
                    .w_full()
                    .mt(px(16.0))
                    .pt(px(12.0))
                    .border_t_1()
                    .border_color(rgb(theme.border))
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .text_size(px(type_scale::BODY))
                            .line_height(relative(1.45))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(summary_text),
                    )
                    .child(legend),
            );

        let mut body = div()
            .id("library-scroll")
            .flex()
            .flex_col()
            .flex_1()
            .min_h(px(0.0))
            .w_full()
            .h_full()
            .overflow_y_scroll()
            .px(px(MAIN_PAD_X))
            .pt(px(22.0))
            .pb(px(MAIN_PAD_BOTTOM + 10.0))
            .child(header);

        if library.is_empty() {
            body = body.child(library_empty(&theme, lang, cx));
        } else {
            // A sparse shelf gets slightly taller plates so the page still
            // reads as composed; a full shelf keeps the denser ratio so two
            // rows fit at the default window size.
            let cover_h = if library.len() <= cols {
                (cover_w * SPARSE_COVER_RATIO).round()
            } else {
                cover_h
            };
            let mut grid = div()
                .flex()
                .flex_wrap()
                .gap_x(px(GRID_GAP_X))
                .gap_y(px(GRID_GAP_Y))
                .w_full()
                .flex_none();
            for (index, game) in library.iter().enumerate() {
                grid = grid.child(library_tile(
                    &theme,
                    lang,
                    index,
                    game,
                    (cover_w, cover_h),
                    now,
                    recent,
                    cx,
                ));
            }
            // The shelf ends with an open slot: the same "Add folder" action as
            // the header, rendered as a dashed cartridge plate.
            grid = grid.child(shelf_add_tile(&theme, lang, cover_w, cover_h, cx));
            body = body.child(grid);
            // Let the shelf breathe when it is short: the quiet footnote is
            // anchored to the bottom of the content column like a colophon.
            body = body.child(div().flex_1().min_h(px(24.0)).w_full());
            body = body.child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .w_full()
                    .flex_none()
                    .mt(px(28.0))
                    .pt(px(14.0))
                    .border_t_1()
                    .border_color(rgb(theme.border))
                    .child(icon_c(icons::INFO, 13.0, rgb(theme.text_faint)))
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .text_size(px(type_scale::META))
                            .line_height(relative(1.5))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(lang.t(
                                "Folders can be added or removed in Settings. Titles come from the ROM header.",
                            )),
                    ),
            );
        }
        body
    }
}

/// Column count and cover plate size for the available content width.
fn shelf_metrics(main_w: f32) -> (usize, f32, f32) {
    let cols: usize = if main_w >= 1620.0 {
        7
    } else if main_w >= 1300.0 {
        6
    } else if main_w >= 1000.0 {
        5
    } else if main_w >= 760.0 {
        4
    } else if main_w >= 540.0 {
        3
    } else {
        2
    };
    let cover_w = ((main_w - GRID_GAP_X * (cols as f32 - 1.0)) / cols as f32)
        .floor()
        .clamp(140.0, 300.0);
    let cover_h = (cover_w * COVER_RATIO).round();
    (cols, cover_w, cover_h)
}

/// Last-played timestamp for a library game: exact path match first, then the
/// normalized comparison `same_rom` applies (case, separators, verbatim
/// prefix), so a game opened under a differently-cased path still shows its
/// "played Nm ago" marker on the card.
fn last_played_for(recent: &[crate::settings::RecentEntry], path: &Path) -> Option<u64> {
    recent
        .iter()
        .find(|entry| entry.path == path)
        .or_else(|| recent.iter().find(|entry| same_rom(&entry.path, path)))
        .map(|entry| entry.last_played)
}

// ---------------------------------------------------------------------------
// Game tile
// ---------------------------------------------------------------------------

fn library_tile(
    theme: &Theme,
    lang: Lang,
    index: usize,
    game: &GameInfo,
    cover: (f32, f32),
    now: u64,
    recent: &[crate::settings::RecentEntry],
    cx: &mut Context<AppView>,
) -> impl IntoElement {
    let theme = *theme;
    let (cover_w, cover_h) = cover;
    let group: SharedString = SharedString::from(format!("library-tile-{index}"));
    let spec = CoverSpec::for_game(game, index);
    let path = game.path.clone();
    let title = display_title(&game.title);
    let filename = game
        .path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_default();
    let rom_title = game.rom_title.trim();
    let caption = if !rom_title.is_empty() && !same_loose_title(rom_title, &game.title) {
        format!("ROM · {rom_title}")
    } else {
        filename
    };
    let size = format_size(game.size);
    let platform = game.platform;
    let title_family = serif_family(&title);
    let title_latin = uses_latin_serif(&title);
    let last_played = last_played_for(recent, &game.path);
    let hover_shadow = vec![
        BoxShadow::new(px(0.0), px(18.0), Hsla::from(rgba(theme.shadow))).blur_radius(px(30.0)),
    ];
    let group_cover = group.clone();
    let group_title = group.clone();
    let group_play = group.clone();
    let group_play_icon = group.clone();

    div()
        .id(("library-card", index))
        .group(group)
        .flex()
        .flex_col()
        .w(px(cover_w))
        .flex_none()
        .cursor_pointer()
        .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
            this.open_rom(path.clone(), window, cx)
        }))
        .child(
            cover_plate(&theme, cover_w, cover_h, &spec)
                .group_hover(group_cover, move |style| style.shadow(hover_shadow.clone())),
        )
        .child(
            div()
                .flex()
                .flex_col()
                .gap(px(4.0))
                .w_full()
                .pt(px(10.0))
                .px(px(1.0))
                .child(
                    div()
                        .flex()
                        .flex_row()
                        .items_center()
                        .gap(px(10.0))
                        .w_full()
                        .h(px(28.0))
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.0))
                                .overflow_hidden()
                                .whitespace_nowrap()
                                .text_ellipsis()
                                .font_family(title_family.unwrap_or(FONT_SANS))
                                .font_weight(if title_family.is_some() {
                                    FontWeight::NORMAL
                                } else {
                                    FontWeight::SEMIBOLD
                                })
                                .text_size(px(if title_latin {
                                    24.0
                                } else if title_family.is_some() {
                                    22.0
                                } else {
                                    16.0
                                }))
                                .line_height(relative(1.05))
                                .text_color(rgb(theme.text))
                                .group_hover(group_title, move |style| {
                                    style.text_color(rgb(theme.accent))
                                })
                                .child(title),
                        )
                        .child(
                            div()
                                .relative()
                                .flex()
                                .items_center()
                                .justify_center()
                                .size(px(28.0))
                                .flex_none()
                                .rounded_full()
                                .bg(rgb(theme.surface_raised))
                                .border_1()
                                .border_color(rgb(theme.border_strong))
                                .group_hover(group_play, move |style| {
                                    style.bg(rgb(theme.accent)).border_color(rgb(theme.accent))
                                })
                                .child(icon_c(icons::PLAY, 11.0, rgb(theme.text)))
                                .child(
                                    div()
                                        .absolute()
                                        .inset_0()
                                        .flex()
                                        .items_center()
                                        .justify_center()
                                        .opacity(0.0)
                                        .group_hover(group_play_icon, |style| style.opacity(1.0))
                                        .child(icon_c(icons::PLAY, 11.0, rgb(theme.accent_text))),
                                ),
                        ),
                )
                .child(
                    div()
                        .flex()
                        .flex_row()
                        .items_center()
                        .gap(px(7.0))
                        .h(px(20.0))
                        .w_full()
                        .min_w(px(0.0))
                        .child(platform_tag(&theme, platform.short()))
                        .child(
                            div()
                                .flex_none()
                                .text_size(px(type_scale::META))
                                .line_height(relative(1.0))
                                .font_family(FONT_MONO)
                                .text_color(rgb(theme.text_muted))
                                .child(size),
                        )
                        .when_some(last_played, |this, ts| {
                            this.child(status_dot(rgb(theme.accent), 5.0)).child(
                                div()
                                    .min_w(px(0.0))
                                    .overflow_hidden()
                                    .text_ellipsis()
                                    .whitespace_nowrap()
                                    .text_size(px(type_scale::META))
                                    .line_height(relative(1.2))
                                    .font_family(FONT_SANS)
                                    .text_color(rgb(theme.text_muted))
                                    .child(rel_time_at(lang, now, ts)),
                            )
                        }),
                )
                .child(
                    div()
                        .w_full()
                        .text_size(px(type_scale::CAPTION))
                        .line_height(relative(1.3))
                        .font_family(FONT_MONO)
                        .text_color(rgb(theme.text_faint))
                        .overflow_hidden()
                        .whitespace_nowrap()
                        .text_ellipsis()
                        .child(caption),
                ),
        )
}

fn platform_tag(theme: &Theme, label: &'static str) -> Div {
    div()
        .flex()
        .items_center()
        .justify_center()
        .h(px(20.0))
        .px(px(6.0))
        .flex_none()
        .rounded(px(4.0))
        .border_1()
        .border_color(rgb(theme.border_strong))
        .text_size(px(type_scale::MICRO))
        .line_height(relative(1.0))
        .font_family(FONT_MONO)
        .font_weight(FontWeight::SEMIBOLD)
        .text_color(rgb(theme.text_muted))
        .child(label)
}

/// The dashed "open slot" at the end of the shelf. It is the same Add folder
/// action as the header button, without changing any library behaviour.
fn shelf_add_tile(
    theme: &Theme,
    lang: Lang,
    w: f32,
    h: f32,
    cx: &mut Context<AppView>,
) -> impl IntoElement {
    let theme = *theme;
    let group: SharedString = SharedString::from("library-shelf-add");
    let group_plate = group.clone();
    let group_plus = group.clone();
    div()
        .id("library-add-tile")
        .group(group)
        .flex()
        .flex_col()
        .w(px(w))
        .flex_none()
        .cursor_pointer()
        .on_click(
            cx.listener(|this, _: &ClickEvent, _, cx| {
                this.open_browser(BrowserMode::AddFolder, cx)
            }),
        )
        .child(
            div()
                .relative()
                .flex()
                .flex_col()
                .items_center()
                .justify_center()
                .gap(px(9.0))
                .w_full()
                .h(px(h))
                .flex_none()
                .rounded(px(14.0))
                .border_1()
                .border_dashed()
                .border_color(rgb(theme.border_strong))
                .px(px(16.0))
                .text_center()
                .group_hover(group_plate, move |style| {
                    style
                        .border_color(rgb(theme.accent))
                        .bg(rgb(theme.surface_raised))
                })
                .child(
                    div()
                        .flex()
                        .items_center()
                        .justify_center()
                        .size(px(42.0))
                        .flex_none()
                        .rounded_full()
                        .bg(rgb(theme.primary))
                        .group_hover(group_plus, move |style| style.bg(rgb(theme.accent)))
                        .child(icon_c(icons::PLUS, 17.0, rgb(theme.primary_text))),
                )
                .child(
                    div()
                        .text_size(px(type_scale::TITLE))
                        .line_height(relative(1.2))
                        .font_family(FONT_SANS)
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(rgb(theme.text))
                        .child(lang.t("Add folder")),
                ),
        )
}

// ---------------------------------------------------------------------------
// Empty state
// ---------------------------------------------------------------------------

fn library_empty(theme: &Theme, lang: Lang, cx: &mut Context<AppView>) -> impl IntoElement {
    let theme = *theme;
    let serif = i18n::lang_uses_serif(lang);
    let heading_size = if serif { 48.0 } else { 34.0 };
    let add_button =
        div()
            .id("library-empty-add")
            .flex()
            .items_center()
            .gap(px(8.0))
            .h(px(44.0))
            .px(px(18.0))
            .flex_none()
            .rounded_full()
            .bg(rgb(theme.primary))
            .text_color(rgb(theme.primary_text))
            .text_size(px(type_scale::BODY))
            .line_height(relative(1.0))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::SEMIBOLD)
            .cursor_pointer()
            .hover(move |style| style.bg(rgb(theme.primary_hover)))
            .active(|style| style.opacity(0.88))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                this.open_browser(BrowserMode::AddFolder, cx)
            }))
            .child(icon_c(icons::FOLDER_OPEN, 16.0, rgb(theme.primary_text)))
            .child(lang.t("Add folder"));
    let open_button = div()
        .id("library-empty-open")
        .flex()
        .items_center()
        .gap(px(8.0))
        .h(px(44.0))
        .px(px(18.0))
        .flex_none()
        .rounded_full()
        .bg(rgb(theme.surface_raised))
        .border_1()
        .border_color(rgb(theme.border_strong))
        .text_color(rgb(theme.text))
        .text_size(px(type_scale::BODY))
        .line_height(relative(1.0))
        .font_family(FONT_SANS)
        .font_weight(FontWeight::MEDIUM)
        .cursor_pointer()
        .hover(move |style| style.bg(rgb(theme.surface_hover)))
        .active(|style| style.opacity(0.86))
        .on_click(
            cx.listener(|this, _: &ClickEvent, _, cx| this.open_browser(BrowserMode::OpenRom, cx)),
        )
        .child(icon_c(icons::PLAY, 13.0, rgb(theme.accent)))
        .child(lang.t("Open a ROM"));

    div()
        .flex()
        .flex_row()
        .items_center()
        .justify_between()
        .gap(px(40.0))
        .w_full()
        .flex_none()
        .pt(px(22.0))
        .pb(px(18.0))
        .child(
            div()
                .flex()
                .flex_col()
                .flex_1()
                .min_w(px(0.0))
                .max_w(px(560.0))
                .child(
                    div()
                        .flex()
                        .flex_row()
                        .items_end()
                        .gap(px(7.0))
                        .child(
                            div()
                                .text_size(px(heading_size))
                                .line_height(relative(if serif { 0.98 } else { 1.14 }))
                                .font_family(i18n::serif_font(lang))
                                .font_weight(if serif {
                                    FontWeight::NORMAL
                                } else {
                                    FontWeight::SEMIBOLD
                                })
                                .text_color(rgb(theme.text))
                                .child(lang.t("Your library is empty")),
                        )
                        .child(
                            div()
                                .flex_none()
                                .size(px(if serif { 8.0 } else { 6.0 }))
                                .rounded(px(2.0))
                                .bg(rgb(theme.accent))
                                .mb(px(if serif { 8.0 } else { 5.0 })),
                        ),
                )
                .child(
                    div()
                        .mt(px(14.0))
                        .max_w(px(460.0))
                        .text_size(px(type_scale::TITLE))
                        .line_height(relative(1.65))
                        .font_family(FONT_SANS)
                        .text_color(rgb(theme.text_muted))
                        .child(lang.t(
                            "Add a folder and Miyu will scan it for .gb, .gbc and .gba files. Folders are remembered for the next launch.",
                        )),
                )
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(10.0))
                        .mt(px(24.0))
                        .child(add_button)
                        .child(open_button),
                ),
        )
        .child(empty_shelf_specimen(&theme))
}

/// Decorative specimen shelf for the empty state: three typographic covers
/// built by the same cover painter the real games use, resting on an ink rail.
fn empty_shelf_specimen(theme: &Theme) -> Div {
    let plates: [(f32, f32, f32, f32, CoverSpec); 3] = [
        (
            14.0,
            72.0,
            112.0,
            140.0,
            CoverSpec {
                palette: 0,
                template: 0,
                seed: 0xA11CE,
                display: "POCKET".to_string(),
                platform: "GB",
                corner: "NO. 01".to_string(),
                serif: true,
            },
        ),
        (
            148.0,
            42.0,
            132.0,
            165.0,
            CoverSpec {
                palette: 1,
                template: 4,
                seed: 0xB0B,
                display: "LIBRARY".to_string(),
                platform: "GBC",
                corner: "NO. 02".to_string(),
                serif: true,
            },
        ),
        (
            304.0,
            76.0,
            112.0,
            140.0,
            CoverSpec {
                palette: 7,
                template: 2,
                seed: 0xC0FFEE,
                display: "MIYU".to_string(),
                platform: "GBA",
                corner: "NO. 03".to_string(),
                serif: true,
            },
        ),
    ];
    let mut shelf = div().relative().w(px(430.0)).h(px(250.0)).flex_none();
    for (left, top, w, h, spec) in plates {
        shelf = shelf.child(
            div()
                .absolute()
                .left(px(left))
                .top(px(top))
                .child(cover_plate(theme, w, h, &spec)),
        );
    }
    shelf
        .child(
            div()
                .absolute()
                .left(px(0.0))
                .top(px(218.0))
                .right(px(0.0))
                .h(px(3.0))
                .rounded(px(1.5))
                .bg(rgb(theme.text)),
        )
        .child(
            div()
                .absolute()
                .left(px(0.0))
                .top(px(224.0))
                .right(px(0.0))
                .h(px(1.0))
                .bg(rgb(theme.border_strong)),
        )
        .child(
            div()
                .absolute()
                .left(px(0.0))
                .top(px(230.0))
                .size(px(8.0))
                .rounded(px(2.0))
                .bg(rgb(theme.accent)),
        )
}

// ---------------------------------------------------------------------------
// Typographic cover plates
// ---------------------------------------------------------------------------

/// A cover palette: a flat field, a deep title band and two bold inks.
/// Palettes are curated so every combination stays legible and on-brand in
/// both the warm-paper and warm-ink themes.
struct CoverPalette {
    /// Art field background.
    field: u32,
    /// Title band background.
    band: u32,
    /// Bold shape ink.
    accent: u32,
    /// Secondary shape ink.
    accent2: u32,
    /// Title colour on the band.
    title: u32,
    /// Small tag background on the field.
    tag_bg: u32,
    /// Small tag text on the field.
    tag_fg: u32,
    /// Scattered pixel marks on the field.
    meta: u32,
    /// Hairline rule above the title and registration mark.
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
    fn for_game(game: &GameInfo, index: usize) -> Self {
        let hash = hash_game(game);
        let display = cover_label(&game.title);
        let serif = uses_latin_serif(&display);
        let corner = game
            .game_code
            .clone()
            .filter(|code| !code.is_empty())
            .unwrap_or_else(|| format!("NO. {:02}", index + 1));
        Self {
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

/// Loose title comparison (alphanumeric, case-insensitive) used to decide
/// whether the header title adds information beyond the display name.
fn same_loose_title(a: &str, b: &str) -> bool {
    let key = |text: &str| -> String {
        text.chars()
            .filter(|ch| ch.is_alphanumeric())
            .flat_map(|ch| ch.to_lowercase())
            .collect()
    };
    key(a) == key(b)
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

/// Small deterministic PRNG (xorshift64) for pixel marks inside a cover.
struct CoverRng(u64);

impl CoverRng {
    fn new(seed: u64) -> Self {
        Self(seed | 1)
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

fn cover_plate(theme: &Theme, w: f32, h: f32, spec: &CoverSpec) -> Div {
    let pal = &COVER_PALETTES[spec.palette % COVER_PALETTES.len()];
    let band_h = (h * 0.30).clamp(48.0, 78.0).min(h * 0.42);
    let art_h = (h - band_h).max(1.0);
    let mut rng = CoverRng::new(spec.seed);
    let shapes = art_shapes(
        spec.template,
        w,
        art_h,
        pal,
        &mut rng,
        &spec.display,
        spec.serif,
    );
    let ornament = w >= 150.0;

    let mut art_field = div()
        .relative()
        .w_full()
        .h(px(art_h))
        .flex_none()
        .bg(rgb(pal.field))
        .rounded_t(px(COVER_RADIUS))
        .overflow_hidden();
    for shape in shapes {
        art_field = art_field.child(shape);
    }
    art_field = art_field
        .child(
            div()
                .absolute()
                .top(px(COVER_TAG_INSET))
                .left(px(COVER_TAG_INSET))
                .flex()
                .items_center()
                .justify_center()
                .h(px(22.0))
                .px(px(7.0))
                .rounded(px(5.0))
                .bg(rgb(pal.tag_bg))
                .text_size(px(type_scale::MICRO))
                .line_height(relative(1.0))
                .font_family(FONT_MONO)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(rgb(pal.tag_fg))
                .child(spec.platform),
        )
        .child(
            div()
                .absolute()
                .top(px(COVER_TAG_INSET))
                .right(px(COVER_TAG_INSET))
                .flex()
                .items_center()
                .justify_center()
                .h(px(22.0))
                .px(px(7.0))
                .rounded(px(5.0))
                .bg(rgb(pal.tag_bg))
                .text_size(px(type_scale::MICRO))
                .line_height(relative(1.0))
                .font_family(FONT_MONO)
                .font_weight(FontWeight::MEDIUM)
                .text_color(rgb(pal.tag_fg))
                .child(spec.corner.clone()),
        );

    let title_size = cover_title_size(&spec.display, spec.serif, w);
    let band = div()
        .flex()
        .flex_row()
        .items_end()
        .justify_between()
        .gap(px(8.0))
        .w_full()
        .h(px(band_h))
        .flex_none()
        .bg(rgb(pal.band))
        .rounded_b(px(COVER_RADIUS))
        .px(px(12.0))
        .pt(px(6.0))
        .pb(px(8.0))
        .child(
            div()
                .flex()
                .flex_col()
                .gap(px(4.0))
                .flex_1()
                .min_w(px(0.0))
                .child(
                    div()
                        .w(px(20.0))
                        .h(px(2.0))
                        .flex_none()
                        .rounded_full()
                        .bg(rgb(pal.rule)),
                )
                .child(
                    div()
                        .w_full()
                        .min_w(px(0.0))
                        .overflow_hidden()
                        .whitespace_nowrap()
                        .text_ellipsis()
                        .font_family(serif_family(&spec.display).unwrap_or(FONT_SANS))
                        .font_weight(if serif_family(&spec.display).is_some() {
                            FontWeight::NORMAL
                        } else {
                            FontWeight::SEMIBOLD
                        })
                        .text_size(px(title_size))
                        .line_height(relative(0.92))
                        .text_color(rgb(pal.title))
                        .child(spec.display.clone()),
                ),
        )
        .when(ornament, |this| {
            this.child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(15.0))
                    .flex_none()
                    .mb(px(2.0))
                    .rounded(px(3.0))
                    .border_1()
                    .border_color(rgb(pal.rule).opacity(0.7))
                    .child(div().size(px(5.0)).bg(rgb(pal.rule))),
            )
        });

    div()
        .flex()
        .flex_col()
        .w(px(w))
        .h(px(h))
        .flex_none()
        .rounded(px(COVER_RADIUS))
        .overflow_hidden()
        .bg(rgb(pal.field))
        .border_1()
        .border_color(rgb(theme.text).opacity(0.10))
        .shadow(vec![
            BoxShadow::new(px(0.0), px(9.0), Hsla::from(rgba(theme.shadow))).blur_radius(px(18.0)),
        ])
        .child(art_field)
        .child(band)
}

// ---- primitive shapes ------------------------------------------------------

fn rect(left: f32, top: f32, w: f32, h: f32, color: u32) -> Div {
    div()
        .absolute()
        .left(px(left))
        .top(px(top))
        .w(px(w))
        .h(px(h))
        .bg(rgb(color))
}

fn dot(left: f32, top: f32, d: f32, color: u32) -> Div {
    div()
        .absolute()
        .left(px(left))
        .top(px(top))
        .size(px(d))
        .rounded_full()
        .bg(rgb(color))
}

fn pixel_plus(left: f32, top: f32, size: f32, color: u32) -> Div {
    let arm = (size / 3.0).max(1.5);
    div()
        .absolute()
        .left(px(left))
        .top(px(top))
        .size(px(size))
        .child(
            div()
                .absolute()
                .left(px((size - arm) * 0.5))
                .top(px(0.0))
                .w(px(arm))
                .h(px(size))
                .bg(rgb(color)),
        )
        .child(
            div()
                .absolute()
                .left(px(0.0))
                .top(px((size - arm) * 0.5))
                .w(px(size))
                .h(px(arm))
                .bg(rgb(color)),
        )
}

/// A handful of pixel stars / crosses scattered over the upper field.
fn stars(w: f32, h: f32, color: u32, rng: &mut CoverRng, count: usize) -> Vec<Div> {
    let mut out = Vec::with_capacity(count);
    for _ in 0..count {
        let x = w * (0.07 + rng.unit() * 0.84);
        let y = h * (0.24 + rng.unit() * 0.42);
        let size = 2.5 + rng.unit() * 3.5;
        if rng.next().is_multiple_of(3) {
            out.push(pixel_plus(x, y, size * 2.2, color));
        } else {
            out.push(rect(x, y, size, size, color));
        }
    }
    out
}

/// Six flat compositions, all built from rectangles, circles and one serif
/// glyph. The template index selects the composition.
fn art_shapes(
    template: usize,
    w: f32,
    h: f32,
    pal: &CoverPalette,
    rng: &mut CoverRng,
    display: &str,
    _serif: bool,
) -> Vec<Div> {
    let mut shapes: Vec<Div> = Vec::new();
    let star_count = 3 + (rng.next() % 3) as usize;
    shapes.extend(stars(w, h, pal.meta, rng, star_count));

    match template % 6 {
        // 0 · Rising sun over a stepped ridge.
        0 => {
            let d = w * 0.64;
            let left = w * 0.46;
            let top = h * 0.16;
            shapes.push(dot(left, top, d, pal.accent));
            shapes.push(rect(0.0, top + d * 0.42, w, h * 0.075, pal.field));
            shapes.push(rect(0.0, top + d * 0.63, w, h * 0.045, pal.field));
            shapes.push(rect(0.0, h * 0.80, w, (h * 0.024).max(2.0), pal.accent2));
            shapes.push(rect(0.0, h * 0.86, w * 0.46, h * 0.14, pal.band));
            shapes.push(rect(w * 0.46, h * 0.90, w * 0.26, h * 0.10, pal.band));
            shapes.push(rect(w * 0.72, h * 0.84, w * 0.28, h * 0.16, pal.band));
        }
        // 1 · Orbit: a large ring around a solid core.
        1 => {
            let d = w * 0.66;
            let left = w * 0.36;
            let top = h * 0.12;
            shapes.push(
                div()
                    .absolute()
                    .left(px(left))
                    .top(px(top))
                    .size(px(d))
                    .rounded_full()
                    .border_2()
                    .border_color(rgb(pal.accent2)),
            );
            shapes.push(dot(left + d * 0.36, top + d * 0.36, d * 0.28, pal.accent));
            shapes.push(dot(w * 0.10, h * 0.16, w * 0.13, pal.accent2));
            shapes.push(rect(w * 0.10, h * 0.44, 4.0, h * 0.44, pal.accent));
            shapes.push(rect(w * 0.08, h * 0.90, w * 0.30, 3.0, pal.accent2));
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
                    shapes.push(rect(
                        start_x + col as f32 * step,
                        start_y + row as f32 * step,
                        cell,
                        cell,
                        color,
                    ));
                }
            }
            let bx = w * 0.08;
            let by = h * 0.34;
            let bw = w * 0.24;
            let bh = h * 0.40;
            shapes.push(rect(bx, by, bw, bh, pal.accent2));
            shapes.push(rect(
                bx + bw * 0.28,
                by + bh * 0.28,
                bw * 0.44,
                bw * 0.44,
                pal.field,
            ));
            shapes.push(rect(w * 0.08, h * 0.16, w * 0.22, 3.0, pal.accent));
            shapes.push(rect(w * 0.08, h * 0.86, w * 0.14, h * 0.14, pal.band));
        }
        // 3 · Staircase rising to the right under a small ringed sun.
        3 => {
            let unit = h * 0.17;
            shapes.push(dot(w * 0.10, h * 0.14, w * 0.28, pal.accent2));
            shapes.push(dot(
                w * 0.10 + w * 0.085,
                h * 0.14 + w * 0.085,
                w * 0.11,
                pal.field,
            ));
            shapes.push(rect(0.0, h - unit, w * 0.24, unit, pal.accent));
            shapes.push(rect(
                w * 0.24,
                h - unit * 1.8,
                w * 0.24,
                unit * 1.8,
                pal.accent2,
            ));
            shapes.push(rect(
                w * 0.48,
                h - unit * 2.7,
                w * 0.24,
                unit * 2.7,
                pal.accent,
            ));
            shapes.push(rect(
                w * 0.72,
                h - unit * 3.7,
                w * 0.28,
                unit * 3.7,
                pal.accent2,
            ));
            shapes.push(rect(w * 0.08, h * 0.56, w * 0.24, 3.0, pal.accent2));
        }
        // 4 · Monogram: one oversized italic initial, bled off the right edge.
        4 => {
            let initial = display
                .chars()
                .find(|ch| ch.is_alphanumeric())
                .unwrap_or('M');
            let family = serif_family(display);
            let latin_serif = family == Some(FONT_SERIF);
            // Keep the monogram below the rounded top-right corner: its ink
            // overhangs the tight 0.8 line box, so leave the corner radius plus
            // that overhang clear instead of bleeding it over the cutout.
            // Keep the monogram below the rounded top-right corner. Tight
            // line-height and tall ascenders let ink overhang the line box, so
            // leave the corner radius plus that overhang clear; the decorative
            // glyph may still clip at the bottom of the art field, not the corner.
            let big = if latin_serif { h * 0.82 } else { h * 0.66 }.max(72.0);
            let top = (h * 0.22).max(COVER_RADIUS + 16.0);
            let mut glyph = div()
                .absolute()
                .right(px(w * 0.06))
                .top(px(top))
                .flex()
                .items_center()
                .justify_center()
                .font_family(family.unwrap_or(FONT_SANS))
                .font_weight(if family.is_some() {
                    FontWeight::NORMAL
                } else {
                    FontWeight::BOLD
                })
                .text_size(px(big))
                .line_height(relative(0.8))
                .text_color(rgb(pal.accent))
                .child(initial.to_string());
            if latin_serif {
                glyph = glyph.italic();
            }
            shapes.push(glyph);
            shapes.push(rect(w * 0.08, h * 0.68, w * 0.30, 3.0, pal.accent2));
            shapes.push(rect(w * 0.08, h * 0.76, w * 0.11, w * 0.11, pal.accent2));
            shapes.push(rect(w * 0.14, h * 0.18, 4.0, h * 0.22, pal.accent2));
            shapes.push(dot(w * 0.86, h * 0.82, w * 0.09, pal.accent2));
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
                shapes.push(
                    div()
                        .absolute()
                        .left(px(x))
                        .top(px(h - bh))
                        .w(px(bw))
                        .h(px(bh))
                        .rounded_t(px(5.0))
                        .bg(rgb(color)),
                );
            }
            shapes.push(dot(w * 0.09, h * 0.14, w * 0.30, pal.accent2));
            shapes.push(dot(
                w * 0.09 + w * 0.075,
                h * 0.14 + w * 0.075,
                w * 0.15,
                pal.field,
            ));
            shapes.push(rect(w * 0.09, h * 0.60, w * 0.34, 4.0, pal.accent));
            shapes.push(rect(w * 0.09, h * 0.68, w * 0.22, 4.0, pal.accent2));
            shapes.push(rect(w * 0.09, h * 0.76, w * 0.12, 4.0, pal.accent));
        }
    }
    shapes
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::library::Platform;
    use crate::settings::RecentEntry;
    use std::path::PathBuf;

    #[test]
    fn cover_layers_carry_the_radius_because_gpui_clips_only_rectangles() {
        // GPUI 0.3's content mask is rectangular: rounding + overflow_hidden on
        // the plate does not clip its children. The full-bleed art and band
        // layers must round their own corners, and the tags stay inset.
        let source = include_str!("library.rs");
        assert!(source.contains("const COVER_RADIUS: f32 = 14.0;"));
        assert!(source.contains("const COVER_TAG_INSET: f32 = 11.0;"));
        assert!(source.contains(".rounded_t(px(COVER_RADIUS))"));
        assert!(source.contains(".rounded_b(px(COVER_RADIUS))"));
        assert!(source.contains(".rounded(px(COVER_RADIUS))"));
        assert!(source.contains(".top(px(COVER_TAG_INSET))"));
        assert!(source.contains(".left(px(COVER_TAG_INSET))"));
        assert!(source.contains(".right(px(COVER_TAG_INSET))"));
        // Template 4's monogram must stay below the top-right corner arc.
        assert!(source.contains("COVER_RADIUS + 16.0"));
    }

    #[test]
    fn header_caption_is_only_added_when_header_and_display_title_differ() {
        let mut hack = game("宝可梦水银", r"C:\Games\宝可梦水银.gba", Some("BPRE"));
        hack.rom_title = "POKEMON FIRE".to_string();
        assert!(!same_loose_title(&hack.rom_title, &hack.title));

        let retail = game("POKEMON FIRE", r"C:\Games\pokemon-fire.gba", Some("BPRE"));
        assert!(same_loose_title(&retail.rom_title, &retail.title));
        assert!(same_loose_title("Pokemon Fire", "POKEMON FIRE"));
        assert!(!same_loose_title("宝可梦水银", "POKEMON FIRE"));
    }

    fn game(title: &str, path: &str, game_code: Option<&str>) -> GameInfo {
        GameInfo {
            path: PathBuf::from(path),
            title: title.to_string(),
            rom_title: title.to_string(),
            platform: Platform::Gba,
            size: 16 * 1024 * 1024,
            game_code: game_code.map(str::to_string),
        }
    }

    #[test]
    fn shelf_metrics_match_the_documented_columns_at_1320_and_1040() {
        // main_w = viewport - 84 px rail - 2 * 40 px page padding.
        let cases = [
            (1320.0, 5usize),
            (1040.0, 4),
            (1600.0, 6),
            (1920.0, 7),
            (1100.0, 4),
        ];
        for (vp_w, expected_cols) in cases {
            let main_w = vp_w - SIDEBAR_WIDTH - 2.0 * MAIN_PAD_X;
            let (cols, cover_w, cover_h) = shelf_metrics(main_w);
            assert_eq!(cols, expected_cols, "viewport {vp_w}");
            let used = cols as f32 * cover_w + GRID_GAP_X * (cols as f32 - 1.0);
            assert!(
                used <= main_w + 0.01,
                "{vp_w}: {cols} * {cover_w} + gaps = {used} > {main_w}"
            );
            // Floor division leaves less than one pixel per column unused.
            assert!((main_w - used) < cols as f32 + 0.01);
            assert!((140.0..=300.0).contains(&cover_w));
            assert!((cover_h - (cover_w * COVER_RATIO).round()).abs() < 0.01);
        }
    }

    #[test]
    fn cover_spec_is_deterministic_per_game_and_path_sensitive() {
        let a = game("POKEMON FIRE", r"C:\roms\pokemon-fire.gba", Some("BPRE"));
        let a_again = a.clone();
        let b = game("POKEMON FIRE", r"D:\backup\pokemon-fire.gba", Some("BPRE"));
        let sa = CoverSpec::for_game(&a, 0);
        let sa_again = CoverSpec::for_game(&a_again, 0);
        assert_eq!(sa.palette, sa_again.palette);
        assert_eq!(sa.template, sa_again.template);
        assert_eq!(sa.seed, sa_again.seed);
        assert_eq!(sa.display, "Fire");
        assert!(sa.serif);
        assert_eq!(sa.corner, "BPRE");
        // Different path, same title: different hash (seed), as documented.
        let sb = CoverSpec::for_game(&b, 0);
        assert_ne!(sa.seed, sb.seed);
        // The index only fills the fallback corner; palette/template/seed stay
        // tied to the ROM, so a rescan reordering the shelf keeps the art.
        let reordered = CoverSpec::for_game(&a, 7);
        assert_eq!(
            (reordered.palette, reordered.template, reordered.seed),
            (sa.palette, sa.template, sa.seed)
        );
        let no_code = game("KORO", r"C:\roms\koro.gbc", None);
        let first = CoverSpec::for_game(&no_code, 0);
        let later = CoverSpec::for_game(&no_code, 4);
        assert_eq!(first.corner, "NO. 01");
        assert_eq!(later.corner, "NO. 05");
        assert_eq!(first.display, "KORO");
        assert_eq!(first.palette, later.palette);
        let empty_code = game("Balatro", r"C:\roms\balatro.gba", Some(""));
        assert_eq!(CoverSpec::for_game(&empty_code, 2).corner, "NO. 03");
        assert_eq!(CoverSpec::for_game(&empty_code, 2).display, "Balatro");
    }

    #[test]
    fn last_played_for_matches_normalized_paths() {
        let entries = vec![
            RecentEntry {
                path: PathBuf::from(r"C:\roms\Koro.gbc"),
                title: "KORO".into(),
                platform: Platform::Gbc,
                last_played: 1_700_000_000,
            },
            RecentEntry {
                path: PathBuf::from(r"D:\roms\other.gba"),
                title: "Other".into(),
                platform: Platform::Gba,
                last_played: 1_600_000_000,
            },
        ];
        assert_eq!(
            last_played_for(&entries, Path::new(r"C:\roms\Koro.gbc")),
            Some(1_700_000_000)
        );
        // Case / separator / verbatim differences still find the entry.
        assert_eq!(
            last_played_for(&entries, Path::new(r"c:/roms/koro.gbc")),
            Some(1_700_000_000)
        );
        assert_eq!(
            last_played_for(&entries, Path::new(r"\\?\C:\roms\Koro.gbc")),
            Some(1_700_000_000)
        );
        assert_eq!(
            last_played_for(&entries, Path::new(r"C:\roms\Koro.gba")),
            None
        );
        assert_eq!(last_played_for(&[], Path::new(r"C:\roms\Koro.gbc")), None);
    }

    #[test]
    fn cover_title_size_keeps_long_display_words_readable() {
        // Short serif words scale up with the plate; long words step down.
        let short = cover_title_size("Fire", true, 201.0);
        let long = cover_title_size("Adventure", true, 201.0);
        assert!(short > long);
        assert!(long >= 23.0);
        // Small plates never drop below the 0.74 scale floor: 4-letter words
        // use the 40 px base, 1–3 letter words the 44 px base.
        assert_eq!(
            cover_title_size("KORO", true, 100.0),
            (40.0f32 * 0.74).round()
        );
        assert_eq!(
            cover_title_size("GB", true, 100.0),
            (44.0f32 * 0.74).round()
        );
        // Sans/CJK labels step down for longer copy too.
        let sans_short = cover_title_size("宝可梦", false, 201.0);
        let sans_long = cover_title_size("宝可梦水银", false, 201.0);
        assert!(sans_short >= sans_long);
    }
}
