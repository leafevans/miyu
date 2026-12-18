// SPDX-License-Identifier: MPL-2.0
//! Library page: scanned ROM folders as a clean card grid.

use gpui::prelude::*;
use gpui::{
    ClickEvent, Context, FontWeight, IntoElement, ParentElement, Styled, Window, div,
    linear_color_stop, linear_gradient, px, relative, rgb,
};

use crate::app::{AppView, MAIN_PAD_X, SIDEBAR_WIDTH};
use crate::browser::BrowserMode;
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
        let library = self.library.clone();
        let folder_count = self.settings.library_dirs.len();
        let recent = self.recent.clone();
        let vp = window.viewport_size();
        let main_w = (f32::from(vp.width) - SIDEBAR_WIDTH - 2.0 * MAIN_PAD_X).max(320.0);
        let gap = 14.0;
        let cols: usize = if main_w >= 840.0 {
            3
        } else if main_w >= 580.0 {
            2
        } else {
            1
        };
        let card_w = ((main_w - gap * (cols as f32 - 1.0)) / cols as f32)
            .floor()
            .max(230.0);

        let add_button = div()
            .id("library-add-folder")
            .flex()
            .items_center()
            .gap(px(7.0))
            .h(px(32.0))
            .px(px(11.0))
            .flex_none()
            .rounded(px(9.0))
            .bg(rgb(theme.primary))
            .text_color(rgb(theme.primary_text))
            .text_size(px(12.0))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::SEMIBOLD)
            .cursor_pointer()
            .hover(|style| style.bg(rgb(theme.primary_hover)))
            .active(|style| style.opacity(0.88))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                this.open_browser(BrowserMode::AddFolder, cx)
            }))
            .child(icon_c(icons::PLUS, 13.0, rgb(theme.primary_text)))
            .child("Add folder");
        let rescan_button = div()
            .id("library-rescan")
            .flex()
            .items_center()
            .gap(px(7.0))
            .h(px(32.0))
            .px(px(11.0))
            .flex_none()
            .rounded(px(9.0))
            .bg(rgb(theme.surface))
            .border_1()
            .border_color(rgb(theme.border))
            .text_color(rgb(theme.text))
            .text_size(px(12.0))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::MEDIUM)
            .cursor_pointer()
            .hover(|style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .border_color(rgb(theme.border_strong))
            })
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.rescan_library(cx)))
            .child(icon_c(icons::REFRESH, 13.0, rgb(theme.text)))
            .child("Rescan");

        let header = div()
            .flex()
            .flex_row()
            .items_end()
            .justify_between()
            .gap(px(16.0))
            .w_full()
            .mb(px(20.0))
            .flex_none()
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(5.0))
                    .flex_1()
                    .min_w(px(0.0))
                    .child(
                        div()
                            .text_size(px(24.0))
                            .line_height(relative(1.15))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::BOLD)
                            .text_color(rgb(theme.text))
                            .child("Library"),
                    )
                    .child(
                        div()
                            .text_size(px(12.0))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(if library.is_empty() {
                                "Add a folder of ROMs to build your collection.".to_string()
                            } else {
                                format!(
                                    "{} {} across {} {}",
                                    library.len(),
                                    if library.len() == 1 { "game" } else { "games" },
                                    folder_count,
                                    if folder_count == 1 {
                                        "folder"
                                    } else {
                                        "folders"
                                    }
                                )
                            }),
                    ),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.0))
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
            .pt(px(24.0))
            .pb(px(26.0))
            .child(header);

        if library.is_empty() {
            body = body.child(
                div()
                    .w_full()
                    .rounded(px(18.0))
                    .border_1()
                    .border_dashed()
                    .border_color(rgb(theme.border_strong))
                    .bg(rgb(theme.surface))
                    .px(px(28.0))
                    .py(px(36.0))
                    .flex()
                    .flex_col()
                    .items_center()
                    .gap(px(8.0))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .size(px(52.0))
                            .rounded(px(16.0))
                            .bg(rgb(theme.surface_hover))
                            .text_color(rgb(theme.text_muted))
                            .mb(px(4.0))
                            .child(icon_c(icons::LIBRARY, 24.0, rgb(theme.text_muted))),
                    )
                    .child(
                        div()
                            .text_size(px(15.0))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(rgb(theme.text))
                            .child("Your library is empty"),
                    )
                    .child(
                        div()
                            .max_w(px(390.0))
                            .text_size(px(12.0))
                            .line_height(relative(1.55))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .text_center()
                            .child("Add a folder and Miyu will scan it for .gb, .gbc and .gba files. Folders are remembered for the next launch."),
                    )
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(8.0))
                            .mt(px(10.0))
                            .child(
                                div()
                                    .id("library-empty-add")
                                    .flex()
                                    .items_center()
                                    .gap(px(7.0))
                                    .h(px(34.0))
                                    .px(px(13.0))
                                    .rounded(px(9.0))
                                    .bg(rgb(theme.primary))
                                    .text_color(rgb(theme.primary_text))
                                    .text_size(px(12.0))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .cursor_pointer()
                                    .hover(|style| style.bg(rgb(theme.primary_hover)))
                                    .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.open_browser(BrowserMode::AddFolder, cx)))
                                    .child(icon_c(icons::FOLDER_OPEN, 14.0, rgb(theme.primary_text)))
                                    .child("Add folder"),
                            )
                            .child(
                                div()
                                    .id("library-empty-open")
                                    .flex()
                                    .items_center()
                                    .gap(px(7.0))
                                    .h(px(34.0))
                                    .px(px(13.0))
                                    .rounded(px(9.0))
                                    .bg(rgb(theme.surface_raised))
                                    .border_1()
                                    .border_color(rgb(theme.border_strong))
                                    .text_color(rgb(theme.text))
                                    .text_size(px(12.0))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::MEDIUM)
                                    .cursor_pointer()
                                    .hover(|style| style.bg(rgb(theme.surface_hover)))
                                    .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.open_browser(BrowserMode::OpenRom, cx)))
                                    .child(icon_c(icons::PLUS, 13.0, rgb(theme.text)))
                                    .child("Open a ROM"),
                            ),
                    ),
            );
        } else {
            let mut grid = div().flex().flex_wrap().gap(px(gap)).w_full();
            for (index, game) in library.iter().enumerate() {
                grid = grid.child(library_card(&theme, index, game, card_w, &recent, cx));
            }
            body = body.child(grid);
            body = body.child(
                div()
                    .mt(px(18.0))
                    .flex()
                    .items_center()
                    .gap(px(6.0))
                    .text_size(px(10.5))
                    .font_family(FONT_MONO)
                    .text_color(rgb(theme.text_faint))
                    .child(icon_c(icons::INFO, 12.0, rgb(theme.text_faint)))
                    .child("Folders can be added or removed in Settings. Titles come from the ROM header."),
            );
        }
        body
    }
}

fn library_card(
    theme: &crate::theme::Theme,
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
    div()
        .id(("library-card", index))
        .flex()
        .flex_col()
        .w(px(width))
        .rounded(px(14.0))
        .bg(rgb(theme.surface))
        .border_1()
        .border_color(rgb(theme.border))
        .overflow_hidden()
        .cursor_pointer()
        .hover(move |style| style.border_color(rgb(hover_border)))
        .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
            this.open_rom(path.clone(), window, cx)
        }))
        .child(
            div()
                .relative()
                .flex()
                .items_center()
                .justify_center()
                .h(px(108.0))
                .w_full()
                .bg(linear_gradient(
                    135.0,
                    linear_color_stop(fg.opacity(0.26), 0.0),
                    linear_color_stop(bg, 1.0),
                ))
                .child(
                    div()
                        .flex()
                        .items_center()
                        .justify_center()
                        .size(px(52.0))
                        .rounded(px(15.0))
                        .bg(rgb(theme.surface).opacity(0.45))
                        .border_1()
                        .border_color(fg.opacity(0.25))
                        .text_color(fg)
                        .child(icon_c(icons::LOGO, 28.0, fg)),
                )
                .child(
                    div()
                        .absolute()
                        .top(px(9.0))
                        .left(px(9.0))
                        .px(px(6.0))
                        .py(px(2.0))
                        .rounded(px(5.0))
                        .bg(rgb(theme.surface).opacity(0.6))
                        .text_color(fg)
                        .text_size(px(8.5))
                        .font_family(FONT_MONO)
                        .font_weight(FontWeight::SEMIBOLD)
                        .child(platform.short()),
                )
                .child(
                    div()
                        .absolute()
                        .top(px(9.0))
                        .right(px(9.0))
                        .flex()
                        .items_center()
                        .justify_center()
                        .size(px(24.0))
                        .rounded_full()
                        .bg(rgb(theme.surface).opacity(0.55))
                        .text_color(fg)
                        .child(icon_c(icons::PLAY, 10.0, fg)),
                ),
        )
        .child(
            div()
                .flex()
                .flex_col()
                .gap(px(5.0))
                .p(px(12.0))
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(6.0))
                        .w_full()
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.0))
                                .text_size(px(13.0))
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
                                    .text_size(px(8.5))
                                    .font_family(FONT_MONO)
                                    .text_color(rgb(theme.text_faint))
                                    .child(code),
                            )
                        }),
                )
                .child(
                    div()
                        .text_size(px(10.0))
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
                        .w_full()
                        .mt(px(2.0))
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .gap(px(6.0))
                                .text_size(px(10.0))
                                .font_family(FONT_SANS)
                                .text_color(rgb(theme.text_muted))
                                .child(format!("{} · {}", platform.long(), size))
                                .when_some(last_played, |this, ts| {
                                    this.child(
                                        div()
                                            .flex()
                                            .items_center()
                                            .gap(px(4.0))
                                            .text_color(rgb(theme.text_faint))
                                            .child(
                                                div()
                                                    .size(px(2.0))
                                                    .rounded_full()
                                                    .bg(rgb(theme.text_faint)),
                                            )
                                            .child(super::rel_time(ts)),
                                    )
                                }),
                        )
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .justify_center()
                                .size(px(24.0))
                                .rounded(px(7.0))
                                .bg(rgb(theme.surface))
                                .text_color(rgb(theme.text_faint))
                                .child(icon_c(icons::CHEVRON_RIGHT, 12.0, rgb(theme.text_faint))),
                        ),
                ),
        )
}
