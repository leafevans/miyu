// SPDX-License-Identifier: MPL-2.0
//! Library page: scanned ROM folders as a warm, editorial card grid.

use gpui::prelude::*;
use gpui::{
    ClickEvent, Context, FontWeight, IntoElement, ParentElement, Styled, Window, div,
    linear_color_stop, linear_gradient, px, relative, rgb,
};

use crate::app::{AppView, MAIN_PAD_X, SIDEBAR_WIDTH};
use crate::browser::BrowserMode;
use crate::components::status_dot;
use crate::i18n::{self, Lang};
use crate::icons::{self, icon_c};
use crate::library::{GameInfo, format_size};
use crate::theme::{FONT_MONO, FONT_SANS};

impl AppView {
    pub(crate) fn render_library(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let theme = self.theme();
        let lang = self.lang;
        let library = self.library.clone();
        let folder_count = self.settings.library_dirs.len();
        let recent = self.recent.clone();
        let vp = window.viewport_size();
        let main_w = (f32::from(vp.width) - SIDEBAR_WIDTH - 2.0 * MAIN_PAD_X).max(320.0);
        let gap = 18.0;
        let fitted: usize = if main_w >= 1560.0 {
            5
        } else if main_w >= 1200.0 {
            4
        } else if main_w >= 840.0 {
            3
        } else if main_w >= 580.0 {
            2
        } else {
            1
        };
        // Few items should fill the width instead of leaving an empty right side.
        let cols = fitted.min(library.len().max(1));
        let card_w = ((main_w - gap * (cols as f32 - 1.0)) / cols as f32)
            .floor()
            .max(230.0);

        let add_button = div()
            .id("library-add-folder")
            .flex()
            .items_center()
            .gap(px(8.0))
            .h(px(40.0))
            .px(px(15.0))
            .flex_none()
            .rounded(px(11.0))
            .bg(rgb(theme.primary))
            .text_color(rgb(theme.primary_text))
            .text_size(px(13.5))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::SEMIBOLD)
            .cursor_pointer()
            .hover(|style| style.bg(rgb(theme.primary_hover)))
            .active(|style| style.opacity(0.88))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                this.open_browser(BrowserMode::AddFolder, cx)
            }))
            .child(icon_c(icons::PLUS, 15.0, rgb(theme.primary_text)))
            .child(lang.t("Add folder"));
        let rescan_button = div()
            .id("library-rescan")
            .flex()
            .items_center()
            .gap(px(8.0))
            .h(px(40.0))
            .px(px(15.0))
            .flex_none()
            .rounded(px(11.0))
            .bg(rgb(theme.surface))
            .border_1()
            .border_color(rgb(theme.border_strong))
            .text_color(rgb(theme.text))
            .text_size(px(13.5))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::MEDIUM)
            .cursor_pointer()
            .hover(|style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .border_color(rgb(theme.border_strong))
            })
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.rescan_library(cx)))
            .child(icon_c(icons::REFRESH, 15.0, rgb(theme.text_muted)))
            .child(lang.t("Rescan"));

        let header = div()
            .flex()
            .flex_row()
            .items_end()
            .justify_between()
            .gap(px(16.0))
            .w_full()
            .mb(px(24.0))
            .flex_none()
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(6.0))
                    .flex_1()
                    .min_w(px(0.0))
                    .child(
                        div()
                            .text_size(px(34.0))
                            .line_height(relative(1.1))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::BOLD)
                            .text_color(rgb(theme.text))
                            .child(lang.t("Library")),
                    )
                    .child(
                        div()
                            .text_size(px(14.0))
                            .line_height(relative(1.5))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(if library.is_empty() {
                                lang.t("Add a folder of ROMs to build your collection.")
                                    .to_string()
                            } else {
                                i18n::library_summary(lang, library.len(), folder_count)
                            }),
                    ),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(10.0))
                    .flex_none()
                    .child(rescan_button)
                    .child(add_button),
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
            .pt(px(28.0))
            .pb(px(28.0))
            .child(header);

        if library.is_empty() {
            body = body.child(
                div()
                    .w_full()
                    .rounded(px(24.0))
                    .border_1()
                    .border_dashed()
                    .border_color(rgb(theme.border_strong))
                    .bg(rgb(theme.surface))
                    .px(px(32.0))
                    .py(px(48.0))
                    .flex()
                    .flex_col()
                    .items_center()
                    .gap(px(8.0))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .size(px(64.0))
                            .rounded(px(20.0))
                            .bg(rgb(theme.accent_soft))
                            .border_1()
                            .border_color(rgb(theme.accent).opacity(0.20))
                            .mb(px(6.0))
                            .child(icon_c(icons::LIBRARY, 30.0, rgb(theme.accent))),
                    )
                    .child(
                        div()
                            .text_size(px(20.0))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(rgb(theme.text))
                            .child(lang.t("Your library is empty")),
                    )
                    .child(
                        div()
                            .max_w(px(440.0))
                            .text_size(px(14.0))
                            .line_height(relative(1.6))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .text_center()
                            .child(lang.t(
                                "Add a folder and Miyu will scan it for .gb, .gbc and .gba files. Folders are remembered for the next launch.",
                            )),
                    )
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(10.0))
                            .mt(px(14.0))
                            .child(
                                div()
                                    .id("library-empty-add")
                                    .flex()
                                    .items_center()
                                    .gap(px(8.0))
                                    .h(px(42.0))
                                    .px(px(17.0))
                                    .rounded(px(12.0))
                                    .bg(rgb(theme.primary))
                                    .text_color(rgb(theme.primary_text))
                                    .text_size(px(14.0))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .cursor_pointer()
                                    .hover(|style| style.bg(rgb(theme.primary_hover)))
                                    .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                                        this.open_browser(BrowserMode::AddFolder, cx)
                                    }))
                                    .child(icon_c(icons::FOLDER_OPEN, 16.0, rgb(theme.primary_text)))
                                    .child(lang.t("Add folder")),
                            )
                            .child(
                                div()
                                    .id("library-empty-open")
                                    .flex()
                                    .items_center()
                                    .gap(px(8.0))
                                    .h(px(42.0))
                                    .px(px(17.0))
                                    .rounded(px(12.0))
                                    .bg(rgb(theme.surface_raised))
                                    .border_1()
                                    .border_color(rgb(theme.border_strong))
                                    .text_color(rgb(theme.text))
                                    .text_size(px(14.0))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::MEDIUM)
                                    .cursor_pointer()
                                    .hover(|style| style.bg(rgb(theme.surface_hover)))
                                    .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                                        this.open_browser(BrowserMode::OpenRom, cx)
                                    }))
                                    .child(icon_c(icons::PLUS, 15.0, rgb(theme.text_muted)))
                                    .child(lang.t("Open a ROM")),
                            ),
                    ),
            );
        } else {
            let mut grid = div().flex().flex_wrap().gap(px(gap)).w_full();
            for (index, game) in library.iter().enumerate() {
                grid = grid.child(library_card(&theme, lang, index, game, card_w, &recent, cx));
            }
            body = body.child(grid);
            body = body.child(
                div()
                    .mt(px(20.0))
                    .flex()
                    .items_center()
                    .gap(px(7.0))
                    .text_size(px(12.5))
                    .font_family(FONT_SANS)
                    .text_color(rgb(theme.text_muted))
                    .child(icon_c(icons::INFO, 14.0, rgb(theme.text_faint)))
                    .child(lang.t(
                        "Folders can be added or removed in Settings. Titles come from the ROM header.",
                    )),
            );
        }
        body
    }
}

fn library_card(
    theme: &crate::theme::Theme,
    lang: Lang,
    index: usize,
    game: &GameInfo,
    width: f32,
    recent: &[crate::settings::RecentEntry],
    cx: &mut Context<AppView>,
) -> impl IntoElement {
    let (fg, bg) = theme.platform_tint(game.platform);
    let path = game.path.clone();
    let title = game.title.clone();
    let filename = game
        .path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_default();
    let size = format_size(game.size);
    let platform = game.platform;
    let code = game.game_code.clone();
    let last_played = recent
        .iter()
        .find(|entry| entry.path == game.path)
        .map(|entry| entry.last_played);
    let hover_border = theme.border_strong;
    let card_shadow = theme.card_shadow();
    div()
        .id(("library-card", index))
        .flex()
        .flex_col()
        .w(px(width))
        .rounded(px(20.0))
        .bg(rgb(theme.surface))
        .border_1()
        .border_color(rgb(theme.border))
        .overflow_hidden()
        .cursor_pointer()
        .hover(move |style| {
            style
                .border_color(rgb(hover_border))
                .shadow(card_shadow.clone())
        })
        .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
            this.open_rom(path.clone(), window, cx)
        }))
        .child(
            div()
                .relative()
                .flex()
                .items_center()
                .justify_center()
                .h(px(136.0))
                .w_full()
                .bg(linear_gradient(
                    142.0,
                    linear_color_stop(fg.opacity(if theme.dark { 0.36 } else { 0.30 }), 0.0),
                    linear_color_stop(bg, 1.0),
                ))
                .child(
                    div()
                        .absolute()
                        .right(px(-26.0))
                        .top(px(-30.0))
                        .size(px(132.0))
                        .rounded_full()
                        .border_1()
                        .border_color(fg.opacity(0.16)),
                )
                .child(
                    div()
                        .absolute()
                        .right(px(-6.0))
                        .top(px(-10.0))
                        .size(px(92.0))
                        .rounded_full()
                        .border_1()
                        .border_color(fg.opacity(0.12)),
                )
                .child(
                    div()
                        .flex()
                        .items_center()
                        .justify_center()
                        .size(px(64.0))
                        .rounded(px(18.0))
                        .bg(rgb(theme.surface).opacity(0.55))
                        .border_1()
                        .border_color(fg.opacity(0.28))
                        .text_color(fg)
                        .child(icon_c(icons::LOGO, 34.0, fg)),
                )
                .child(
                    div()
                        .absolute()
                        .top(px(10.0))
                        .left(px(10.0))
                        .flex()
                        .items_center()
                        .justify_center()
                        .h(px(26.0))
                        .px(px(8.0))
                        .rounded(px(8.0))
                        .bg(rgb(theme.surface).opacity(0.88))
                        .border_1()
                        .border_color(fg.opacity(0.20))
                        .text_color(fg)
                        .text_size(px(12.0))
                        .font_family(FONT_MONO)
                        .font_weight(FontWeight::SEMIBOLD)
                        .child(platform.short()),
                )
                .child(
                    div()
                        .absolute()
                        .top(px(10.0))
                        .right(px(10.0))
                        .flex()
                        .items_center()
                        .justify_center()
                        .size(px(30.0))
                        .rounded_full()
                        .bg(rgb(theme.surface).opacity(0.88))
                        .border_1()
                        .border_color(fg.opacity(0.20))
                        .text_color(fg)
                        .child(icon_c(icons::PLAY, 12.0, fg)),
                )
                .when_some(last_played, |this, ts| {
                    this.child(
                        div()
                            .absolute()
                            .bottom(px(10.0))
                            .left(px(10.0))
                            .flex()
                            .items_center()
                            .gap(px(6.0))
                            .h(px(26.0))
                            .px(px(9.0))
                            .rounded(px(8.0))
                            .bg(rgb(theme.surface).opacity(0.88))
                            .border_1()
                            .border_color(fg.opacity(0.16))
                            .text_size(px(12.0))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(rgb(theme.text_muted))
                            .child(status_dot(rgb(theme.accent), 5.0))
                            .child(super::rel_time(lang, ts)),
                    )
                }),
        )
        .child(
            div()
                .flex()
                .flex_col()
                .gap(px(5.0))
                .p(px(16.0))
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(8.0))
                        .w_full()
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.0))
                                .text_size(px(17.0))
                                .line_height(relative(1.3))
                                .font_family(FONT_SANS)
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(rgb(theme.text))
                                .overflow_hidden()
                                .text_ellipsis()
                                .child(title),
                        )
                        .when_some(code, |this, code| {
                            this.child(
                                div()
                                    .flex_none()
                                    .text_size(px(12.0))
                                    .font_family(FONT_MONO)
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(rgb(theme.text_faint))
                                    .child(code),
                            )
                        }),
                )
                .child(
                    div()
                        .text_size(px(12.5))
                        .font_family(FONT_MONO)
                        .text_color(rgb(theme.text_faint))
                        .overflow_hidden()
                        .text_ellipsis()
                        .child(filename),
                )
                .child(
                    div()
                        .flex()
                        .items_center()
                        .justify_between()
                        .gap(px(10.0))
                        .w_full()
                        .mt(px(6.0))
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.0))
                                .text_size(px(13.0))
                                .font_family(FONT_SANS)
                                .text_color(rgb(theme.text_muted))
                                .overflow_hidden()
                                .text_ellipsis()
                                .child(format!("{} · {}", platform.long(), size)),
                        )
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .justify_center()
                                .size(px(28.0))
                                .flex_none()
                                .rounded(px(9.0))
                                .bg(rgb(theme.surface_hover))
                                .border_1()
                                .border_color(rgb(theme.border))
                                .text_color(rgb(theme.text_muted))
                                .child(icon_c(icons::CHEVRON_RIGHT, 14.0, rgb(theme.text_muted))),
                        ),
                ),
        )
}
