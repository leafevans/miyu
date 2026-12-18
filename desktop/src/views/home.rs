// SPDX-License-Identifier: MPL-2.0
//! Home / empty-state view shown on Play when no game is loaded.
//!
//! Layout: status chip + editorial headline, a "new session" hero with a
//! cartridge illustration, the continue-playing shelf and a three-card feature
//! strip. Everything below the headline is driven by the same 1180px column.

use gpui::prelude::*;
use gpui::{
    ClickEvent, Context, FontWeight, Hsla, IntoElement, ParentElement, Styled, Window, div,
    linear_color_stop, linear_gradient, px, relative, rgb,
};

use super::rel_time;
use crate::app::{AppView, MAIN_PAD_X, Page, SIDEBAR_WIDTH};
use crate::browser::BrowserMode;
use crate::components::status_dot;
use crate::i18n;
use crate::icons::{self, icon_c};
use crate::library::Platform;
use crate::theme::{FONT_MONO, FONT_SANS, Theme};

impl AppView {
    pub(crate) fn render_home(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let theme = self.theme();
        let lang = self.lang;
        let recent = self.recent.clone();
        let library_count = self.library.len();
        let error = self.error.clone();

        // The feature strip uses the same content column as the hero so its
        // cards fill the width at normal window sizes and stack when narrow.
        let vp = window.viewport_size();
        let main_w = (f32::from(vp.width) - SIDEBAR_WIDTH - 2.0 * MAIN_PAD_X).max(320.0);
        let content_w = main_w.min(1180.0);
        let feature_cols: usize = if content_w >= 820.0 { 3 } else { 1 };
        let feature_gap = 14.0;
        let feature_w =
            ((content_w - feature_gap * (feature_cols as f32 - 1.0)) / feature_cols as f32).floor();

        let mut inner = div()
            .flex()
            .flex_col()
            .w_full()
            .max_w(px(1180.0))
            .gap(px(0.0))
            .pb(px(2.0));

        if let Some(error) = error {
            inner = inner.child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(10.0))
                    .w_full()
                    .mb(px(14.0))
                    .px(px(14.0))
                    .py(px(11.0))
                    .rounded(px(14.0))
                    .bg(rgb(theme.danger_soft))
                    .border_1()
                    .border_color(rgb(theme.danger).opacity(0.35))
                    .child(icon_c(icons::ALERT, 16.0, rgb(theme.danger)))
                    .child(
                        div()
                            .flex_1()
                            .text_size(px(13.5))
                            .line_height(relative(1.45))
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
                            .size(px(28.0))
                            .flex_none()
                            .rounded(px(8.0))
                            .cursor_pointer()
                            .hover(|style| style.bg(gpui::rgba(0xFFFFFF14)))
                            .on_click(
                                cx.listener(|this, _: &ClickEvent, _, cx| this.clear_error(cx)),
                            )
                            .child(icon_c(icons::X, 14.0, rgb(theme.danger))),
                    ),
            );
        }

        // Status chip: a real pill with a soft mint bed, a haloed status dot and
        // enough type size to read as the page's opening note.
        inner = inner
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .h(px(30.0))
                    .px(px(12.0))
                    .rounded_full()
                    .bg(rgb(theme.accent_soft))
                    .border_1()
                    .border_color(rgb(theme.accent).opacity(0.28))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .size(px(16.0))
                            .flex_none()
                            .rounded_full()
                            .bg(rgb(theme.accent).opacity(0.18))
                            .child(status_dot(rgb(theme.accent), 6.0)),
                    )
                    .child(
                        div()
                            .text_size(px(12.5))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(rgb(theme.accent))
                            .whitespace_nowrap()
                            .child(lang.t("READY WHEN YOU ARE")),
                    ),
            )
            .child(
                div()
                    .mt(px(12.0))
                    .text_size(px(38.0))
                    .line_height(relative(1.1))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::BOLD)
                    .text_color(rgb(theme.text))
                    .child(lang.t("What are we playing?")),
            )
            .child(
                div()
                    .mt(px(7.0))
                    .max_w(px(620.0))
                    .text_size(px(14.5))
                    .line_height(relative(1.55))
                    .font_family(FONT_SANS)
                    .text_color(rgb(theme.text_muted))
                    .child(lang.t(
                        "Pick up a Game Boy, Game Boy Color or Game Boy Advance ROM. Saves and save states stay on this computer.",
                    )),
            );

        // Hero panel: a warm ink-green wash with an illustrated cartridge.
        let primary_button = div()
            .id("home-open-rom")
            .flex()
            .items_center()
            .gap(px(8.0))
            .h(px(42.0))
            .px(px(15.0))
            .rounded(px(12.0))
            .bg(rgb(theme.primary))
            .text_color(rgb(theme.primary_text))
            .text_size(px(14.0))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::SEMIBOLD)
            .cursor_pointer()
            .hover(|style| style.bg(rgb(theme.primary_hover)))
            .active(|style| style.opacity(0.88))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                this.open_browser(BrowserMode::OpenRom, cx)
            }))
            .child(icon_c(icons::PLUS, 16.0, rgb(theme.primary_text)))
            .child(lang.t("Open ROM"))
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .h(px(24.0))
                    .px(px(6.0))
                    .ml(px(4.0))
                    .rounded(px(7.0))
                    .bg(rgb(theme.primary_text).opacity(0.10))
                    .text_size(px(12.0))
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::NORMAL)
                    .text_color(rgb(theme.primary_text).opacity(0.72))
                    .child("Ctrl O"),
            );
        let folder_button = div()
            .id("home-add-folder")
            .flex()
            .items_center()
            .gap(px(8.0))
            .h(px(42.0))
            .px(px(15.0))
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
                this.open_browser(BrowserMode::AddFolder, cx)
            }))
            .child(icon_c(icons::FOLDER, 16.0, rgb(theme.text_muted)))
            .child(lang.t("Add a folder"));

        inner = inner.child(
            div()
                .mt(px(20.0))
                .w_full()
                .relative()
                .overflow_hidden()
                .rounded(px(22.0))
                .border_1()
                .border_color(rgb(theme.border))
                .bg(linear_gradient(
                    118.0,
                    linear_color_stop(rgb(theme.glow_a), 0.0),
                    linear_color_stop(rgb(theme.surface), 1.0),
                ))
                .shadow(theme.card_shadow())
                .flex()
                .flex_row()
                .items_center()
                .justify_between()
                .pl(px(32.0))
                .pr(px(24.0))
                .py(px(24.0))
                .child(
                    div()
                        .flex()
                        .flex_col()
                        .flex_1()
                        .min_w(px(0.0))
                        .pr(px(16.0))
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .gap(px(7.0))
                                .child(icon_c(icons::SPARKLES, 15.0, rgb(theme.accent)))
                                .child(
                                    div()
                                        .text_size(px(12.5))
                                        .font_family(FONT_MONO)
                                        .font_weight(FontWeight::SEMIBOLD)
                                        .text_color(rgb(theme.accent))
                                        .child(lang.t("NEW SESSION")),
                                ),
                        )
                        .child(
                            div()
                                .mt(px(9.0))
                                .text_size(px(28.0))
                                .line_height(relative(1.15))
                                .font_family(FONT_SANS)
                                .font_weight(FontWeight::BOLD)
                                .text_color(rgb(theme.text))
                                .child(lang.t("Choose a ROM and press start")),
                        )
                        .child(
                            div()
                                .mt(px(7.0))
                                .max_w(px(560.0))
                                .text_size(px(14.0))
                                .line_height(relative(1.55))
                                .font_family(FONT_SANS)
                                .text_color(rgb(theme.text_muted))
                                .child(lang.t(
                                    "Open a .gba, .gb or .gbc file from your computer. Your first session is one click away.",
                                )),
                        )
                        .child(
                            div()
                                .flex()
                                .flex_row()
                                .items_center()
                                .gap(px(10.0))
                                .mt(px(16.0))
                                .child(primary_button)
                                .child(folder_button),
                        ),
                )
                .child(hero_cartridge(&theme)),
        );

        // Continue playing header.
        inner = inner.child(
            div()
                .mt(px(22.0))
                .flex()
                .flex_row()
                .items_center()
                .justify_between()
                .w_full()
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(9.0))
                        .child(
                            div()
                                .text_size(px(20.0))
                                .font_family(FONT_SANS)
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(rgb(theme.text))
                                .child(lang.t("Continue playing")),
                        )
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .justify_center()
                                .h(px(24.0))
                                .min_w(px(26.0))
                                .px(px(8.0))
                                .rounded_full()
                                .bg(rgb(theme.surface))
                                .border_1()
                                .border_color(rgb(theme.border))
                                .text_size(px(12.0))
                                .font_family(FONT_MONO)
                                .font_weight(FontWeight::MEDIUM)
                                .text_color(rgb(theme.text_muted))
                                .child(format!("{}", recent.len())),
                        ),
                )
                .child(
                    div()
                        .id("home-view-library")
                        .flex()
                        .items_center()
                        .gap(px(6.0))
                        .h(px(34.0))
                        .px(px(12.0))
                        .rounded(px(10.0))
                        .cursor_pointer()
                        .text_color(rgb(theme.text_muted))
                        .text_size(px(13.5))
                        .font_family(FONT_SANS)
                        .font_weight(FontWeight::MEDIUM)
                        .hover(|style| {
                            style
                                .bg(rgb(theme.surface_hover))
                                .text_color(rgb(theme.text))
                        })
                        .on_click(cx.listener(|this, _: &ClickEvent, window, cx| {
                            this.go_page(Page::Library, window, cx)
                        }))
                        .child(if library_count > 0 {
                            i18n::tf(lang, "Library · {0}", &[&library_count.to_string()])
                        } else {
                            lang.t("Library").to_string()
                        })
                        .child(icon_c(icons::CHEVRON_RIGHT, 14.0, rgb(theme.text_muted))),
                ),
        );

        if recent.is_empty() {
            inner = inner.child(
                div()
                    .mt(px(10.0))
                    .w_full()
                    .rounded(px(18.0))
                    .border_1()
                    .border_dashed()
                    .border_color(rgb(theme.border_strong))
                    .bg(rgb(theme.surface))
                    .px(px(20.0))
                    .py(px(18.0))
                    .flex()
                    .flex_row()
                    .items_center()
                    .justify_between()
                    .gap(px(16.0))
                    .child(
                        div()
                            .flex()
                            .flex_row()
                            .items_center()
                            .gap(px(14.0))
                            .flex_1()
                            .min_w(px(0.0))
                            .child(
                                div()
                                    .flex()
                                    .items_center()
                                    .justify_center()
                                    .size(px(46.0))
                                    .flex_none()
                                    .rounded(px(13.0))
                                    .bg(rgb(theme.surface_hover))
                                    .child(icon_c(icons::CLOCK, 21.0, rgb(theme.text_muted))),
                            )
                            .child(
                                div()
                                    .flex()
                                    .flex_col()
                                    .gap(px(3.0))
                                    .flex_1()
                                    .min_w(px(0.0))
                                    .child(
                                        div()
                                            .text_size(px(15.0))
                                            .font_family(FONT_SANS)
                                            .font_weight(FontWeight::SEMIBOLD)
                                            .text_color(rgb(theme.text))
                                            .child(lang.t("Your recent games will appear here")),
                                    )
                                    .child(
                                        div()
                                            .text_size(px(13.0))
                                            .line_height(relative(1.5))
                                            .font_family(FONT_SANS)
                                            .text_color(rgb(theme.text_muted))
                                            .child(lang.t(
                                                "Open a ROM to start your first session. Miyu remembers the last few games you played.",
                                            )),
                                    ),
                            ),
                    )
                    .child(
                        div()
                            .id("home-empty-open")
                            .flex()
                            .items_center()
                            .gap(px(7.0))
                            .h(px(38.0))
                            .px(px(14.0))
                            .flex_none()
                            .rounded(px(10.0))
                            .bg(rgb(theme.surface_raised))
                            .border_1()
                            .border_color(rgb(theme.border_strong))
                            .text_color(rgb(theme.text))
                            .text_size(px(13.5))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::MEDIUM)
                            .cursor_pointer()
                            .hover(|style| style.bg(rgb(theme.surface_hover)))
                            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                                this.open_browser(BrowserMode::OpenRom, cx)
                            }))
                            .child(icon_c(icons::PLUS, 14.0, rgb(theme.text_muted)))
                            .child(lang.t("Open ROM")),
                    ),
            );
        } else {
            let mut list = div()
                .mt(px(10.0))
                .flex()
                .flex_col()
                .w_full()
                .rounded(px(18.0))
                .bg(rgb(theme.surface))
                .border_1()
                .border_color(rgb(theme.border))
                .overflow_hidden();
            let total = recent.len().min(6);
            for (index, entry) in recent.iter().take(6).enumerate() {
                let path = entry.path.clone();
                let title = entry.title.clone();
                let filename = entry
                    .path
                    .file_name()
                    .map(|name| name.to_string_lossy().into_owned())
                    .unwrap_or_default();
                let platform = entry.platform;
                let when = rel_time(lang, entry.last_played);
                let hover_bg = theme.surface_hover;
                let mut row = div()
                    .id(("home-recent", index))
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(14.0))
                    .h(px(68.0))
                    .px(px(16.0))
                    .w_full()
                    .cursor_pointer()
                    .hover(move |style| style.bg(rgb(hover_bg)))
                    .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                        this.open_rom(path.clone(), window, cx)
                    }))
                    .child(platform_tile(&theme, platform))
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(3.0))
                            .flex_1()
                            .min_w(px(0.0))
                            .child(
                                div()
                                    .text_size(px(15.0))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .text_color(rgb(theme.text))
                                    .overflow_hidden()
                                    .text_ellipsis()
                                    .child(title),
                            )
                            .child(
                                div()
                                    .text_size(px(12.5))
                                    .font_family(FONT_MONO)
                                    .text_color(rgb(theme.text_faint))
                                    .overflow_hidden()
                                    .text_ellipsis()
                                    .child(filename),
                            ),
                    )
                    .child(
                        div()
                            .flex_none()
                            .text_size(px(13.0))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(when),
                    )
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .size(px(34.0))
                            .flex_none()
                            .rounded_full()
                            .bg(rgb(theme.surface_hover))
                            .border_1()
                            .border_color(rgb(theme.border))
                            .child(icon_c(icons::PLAY, 13.0, rgb(theme.text))),
                    );
                if index + 1 < total {
                    row = row.border_b_1().border_color(rgb(theme.border));
                }
                list = list.child(row);
            }
            inner = inner.child(list);
        }

        // Feature strip: three editorial cards with tinted icon tiles, numbered
        // in mono, sized for comfortable scanning rather than fine print.
        let feature_card = |index: &'static str,
                            icon_path: &'static str,
                            title: &'static str,
                            body: &'static str| {
            div()
                .flex()
                .flex_row()
                .items_center()
                .gap(px(14.0))
                .w(px(feature_w))
                .flex_none()
                .px(px(16.0))
                .py(px(16.0))
                .rounded(px(16.0))
                .bg(rgb(theme.surface))
                .border_1()
                .border_color(rgb(theme.border))
                .child(
                    div()
                        .flex()
                        .items_center()
                        .justify_center()
                        .size(px(42.0))
                        .flex_none()
                        .rounded(px(12.0))
                        .bg(rgb(theme.accent_soft))
                        .child(icon_c(icon_path, 19.0, rgb(theme.accent))),
                )
                .child(
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(3.0))
                        .flex_1()
                        .min_w(px(0.0))
                        .pt(px(1.0))
                        .child(
                            div()
                                .flex()
                                .flex_row()
                                .items_center()
                                .justify_between()
                                .gap(px(8.0))
                                .w_full()
                                .child(
                                    div()
                                        .flex_1()
                                        .min_w(px(0.0))
                                        .text_size(px(15.0))
                                        .line_height(relative(1.3))
                                        .font_family(FONT_SANS)
                                        .font_weight(FontWeight::SEMIBOLD)
                                        .text_color(rgb(theme.text))
                                        .child(title),
                                )
                                .child(
                                    div()
                                        .flex_none()
                                        .text_size(px(12.0))
                                        .font_family(FONT_MONO)
                                        .text_color(rgb(theme.text_faint))
                                        .child(index),
                                ),
                        )
                        .child(
                            div()
                                .text_size(px(13.0))
                                .line_height(relative(1.5))
                                .font_family(FONT_SANS)
                                .text_color(rgb(theme.text_muted))
                                .child(body),
                        ),
                )
        };
        let feature_strip = div()
            .mt(px(24.0))
            .w_full()
            .flex()
            .when(feature_cols == 3, |this| this.flex_row())
            .when(feature_cols == 1, |this| this.flex_col())
            .gap(px(feature_gap))
            .child(feature_card(
                "01",
                icons::MONITOR,
                lang.t("Pixel-perfect scaling"),
                lang.t("Crisp nearest-neighbour pixels"),
            ))
            .child(feature_card(
                "02",
                icons::SAVE,
                lang.t("Three save slots"),
                lang.t("F5 saves · F9 loads instantly"),
            ))
            .child(feature_card(
                "03",
                icons::KEYBOARD,
                lang.t("Full keyboard control"),
                lang.t("Remap every game button in Settings"),
            ));
        inner = inner.child(feature_strip);

        div()
            .id("home-scroll")
            .flex()
            .flex_col()
            .items_center()
            .flex_1()
            .min_h(px(0.0))
            .w_full()
            .h_full()
            .overflow_y_scroll()
            .px(px(MAIN_PAD_X))
            .pt(px(24.0))
            .pb(px(20.0))
            .child(inner)
    }
}

/// Tinted platform tile used by the home recents shelf.
fn platform_tile(theme: &Theme, platform: Platform) -> impl IntoElement {
    let (fg, bg) = theme.platform_tint(platform);
    div()
        .flex()
        .items_center()
        .justify_center()
        .flex_none()
        .w(px(46.0))
        .h(px(38.0))
        .rounded(px(11.0))
        .bg(bg)
        .border_1()
        .border_color(fg.opacity(0.22))
        .text_color(fg)
        .font_family(FONT_MONO)
        .font_weight(FontWeight::SEMIBOLD)
        .text_size(px(12.0))
        .child(platform.short())
}

/// Hand-built cartridge illustration for the hero: mint label window, grip
/// lines and a soft halo, drawn with plain elements so it scales cleanly.
fn hero_cartridge(theme: &Theme) -> impl IntoElement {
    let label_fg = rgb(theme.accent_text);
    div()
        .relative()
        .flex()
        .items_center()
        .justify_center()
        .flex_none()
        .size(px(156.0))
        .mr(px(2.0))
        .child(
            div()
                .absolute()
                .top(px(4.0))
                .left(px(4.0))
                .size(px(148.0))
                .rounded_full()
                .bg(linear_gradient(
                    150.0,
                    linear_color_stop(Hsla::from(rgb(theme.accent)).opacity(0.22), 0.0),
                    linear_color_stop(Hsla::from(rgb(theme.accent)).opacity(0.0), 1.0),
                )),
        )
        .child(
            div()
                .absolute()
                .top(px(14.0))
                .left(px(14.0))
                .size(px(128.0))
                .rounded_full()
                .border_1()
                .border_color(rgb(theme.accent).opacity(0.20)),
        )
        .child(
            div()
                .absolute()
                .top(px(18.0))
                .right(px(12.0))
                .size(px(6.0))
                .rounded(px(2.0))
                .bg(rgb(theme.accent).opacity(0.55)),
        )
        .child(
            div()
                .absolute()
                .bottom(px(14.0))
                .left(px(9.0))
                .size(px(5.0))
                .rounded(px(2.0))
                .bg(rgb(theme.accent).opacity(0.40)),
        )
        .child(
            div()
                .relative()
                .flex()
                .flex_col()
                .items_center()
                .justify_between()
                .w(px(94.0))
                .h(px(122.0))
                .px(px(11.0))
                .pt(px(12.0))
                .pb(px(12.0))
                .rounded(px(17.0))
                .bg(linear_gradient(
                    155.0,
                    linear_color_stop(Hsla::from(rgb(theme.accent)).opacity(0.98), 0.0),
                    linear_color_stop(Hsla::from(rgb(theme.accent)).opacity(0.74), 1.0),
                ))
                .border_1()
                .border_color(label_fg.opacity(0.22))
                .shadow(theme.card_shadow())
                .child(
                    div()
                        .flex()
                        .items_center()
                        .justify_center()
                        .w_full()
                        .h(px(48.0))
                        .rounded(px(10.0))
                        .bg(label_fg)
                        .border_1()
                        .border_color(rgb(theme.accent).opacity(0.30))
                        .child(icon_c(icons::LOGO, 26.0, rgb(theme.accent))),
                )
                .child(
                    div()
                        .flex()
                        .flex_col()
                        .items_center()
                        .gap(px(5.0))
                        .child(
                            div()
                                .w(px(36.0))
                                .h(px(3.0))
                                .rounded_full()
                                .bg(label_fg.opacity(0.24)),
                        )
                        .child(
                            div()
                                .w(px(36.0))
                                .h(px(3.0))
                                .rounded_full()
                                .bg(label_fg.opacity(0.24)),
                        )
                        .child(
                            div()
                                .w(px(24.0))
                                .h(px(3.0))
                                .rounded_full()
                                .bg(label_fg.opacity(0.18)),
                        ),
                ),
        )
}
