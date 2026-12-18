// SPDX-License-Identifier: MPL-2.0
//! Home / empty-state view shown on Play when no game is loaded.

use gpui::prelude::*;
use gpui::{
    ClickEvent, Context, FontWeight, Hsla, IntoElement, ParentElement, Styled, Window, div,
    linear_color_stop, linear_gradient, px, relative, rgb,
};

use super::rel_time;
use crate::app::{AppView, Page};
use crate::browser::BrowserMode;
use crate::components::{platform_badge, section_label, status_dot};
use crate::i18n;
use crate::icons::{self, icon_c};
use crate::theme::{FONT_MONO, FONT_SANS};

impl AppView {
    pub(crate) fn render_home(
        &mut self,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let theme = self.theme();
        let lang = self.lang;
        let recent = self.recent.clone();
        let library_count = self.library.len();
        let error = self.error.clone();

        let mut inner = div()
            .flex()
            .flex_col()
            .w_full()
            .max_w(px(1180.0))
            .gap(px(0.0))
            .pb(px(8.0));

        if let Some(error) = error {
            inner = inner.child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(9.0))
                    .w_full()
                    .mb(px(16.0))
                    .px(px(12.0))
                    .py(px(9.0))
                    .rounded(px(10.0))
                    .bg(rgb(theme.danger_soft))
                    .border_1()
                    .border_color(rgb(theme.danger))
                    .text_color(rgb(theme.danger))
                    .child(icon_c(icons::ALERT, 15.0, rgb(theme.danger)))
                    .child(
                        div()
                            .flex_1()
                            .text_size(px(12.0))
                            .font_family(FONT_SANS)
                            .child(error),
                    )
                    .child(
                        div()
                            .id("home-error-dismiss")
                            .flex()
                            .items_center()
                            .justify_center()
                            .size(px(24.0))
                            .rounded(px(6.0))
                            .cursor_pointer()
                            .hover(|style| style.bg(gpui::rgba(0xFFFFFF14)))
                            .on_click(
                                cx.listener(|this, _: &ClickEvent, _, cx| this.clear_error(cx)),
                            )
                            .child(icon_c(icons::X, 13.0, rgb(theme.danger))),
                    ),
            );
        }

        inner = inner
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(7.0))
                    .child(status_dot(rgb(theme.accent), 5.0))
                    .child(section_label(&theme, lang.t("READY WHEN YOU ARE"))),
            )
            .child(
                div()
                    .mt(px(10.0))
                    .text_size(px(31.0))
                    .line_height(relative(1.15))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::BOLD)
                    .text_color(rgb(theme.text))
                    .child(lang.t("What are we playing?")),
            )
            .child(
                div()
                    .mt(px(8.0))
                    .max_w(px(560.0))
                    .text_size(px(13.0))
                    .line_height(relative(1.55))
                    .font_family(FONT_SANS)
                    .text_color(rgb(theme.text_muted))
                    .child(lang.t("Pick up a Game Boy, Game Boy Color or Game Boy Advance ROM. Saves and save states stay on this computer.")),
            );

        // Hero panel
        inner = inner.child(
            div()
                .mt(px(22.0))
                .w_full()
                .relative()
                .overflow_hidden()
                .rounded(px(20.0))
                .border_1()
                .border_color(rgb(theme.border))
                .bg(linear_gradient(
                    118.0,
                    linear_color_stop(Hsla::from(rgb(theme.glow_a)).opacity(0.85), 0.0),
                    linear_color_stop(rgb(theme.surface), 1.0),
                ))
                .px(px(26.0))
                .py(px(24.0))
                .flex()
                .flex_row()
                .items_center()
                .justify_between()
                .child(
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(10.0))
                        .flex_1()
                        .min_w(px(0.0))
                        .pr(px(18.0))
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .gap(px(7.0))
                                .child(icon_c(icons::SPARKLES, 14.0, rgb(theme.accent)))
                                .child(
                                    div()
                                        .text_size(px(10.5))
                                        .font_family(FONT_MONO)
                                        .font_weight(FontWeight::SEMIBOLD)
                                        .text_color(rgb(theme.accent))
                                        .child(lang.t("NEW SESSION")),
                                ),
                        )
                        .child(
                            div()
                                .text_size(px(20.0))
                                .font_family(FONT_SANS)
                                .font_weight(FontWeight::BOLD)
                                .text_color(rgb(theme.text))
                                .child(lang.t("Choose a ROM and press start")),
                        )
                        .child(
                            div()
                                .text_size(px(12.5))
                                .line_height(relative(1.5))
                                .font_family(FONT_SANS)
                                .text_color(rgb(theme.text_muted))
                                .child(lang.t("Open a .gba, .gb or .gbc file from your computer. Your first session is one click away.")),
                        )
                        .child(
                            div()
                                .flex()
                                .flex_row()
                                .items_center()
                                .gap(px(8.0))
                                .mt(px(4.0))
                                .child(
                                    div()
                                        .id("home-open-rom")
                                        .flex()
                                        .items_center()
                                        .gap(px(8.0))
                                        .h(px(36.0))
                                        .px(px(14.0))
                                        .rounded(px(10.0))
                                        .bg(rgb(theme.primary))
                                        .text_color(rgb(theme.primary_text))
                                        .text_size(px(12.5))
                                        .font_family(FONT_SANS)
                                        .font_weight(FontWeight::SEMIBOLD)
                                        .cursor_pointer()
                                        .hover(|style| style.bg(rgb(theme.primary_hover)))
                                        .active(|style| style.opacity(0.88))
                                        .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.open_browser(BrowserMode::OpenRom, cx)))
                                        .child(icon_c(icons::PLUS, 14.0, rgb(theme.primary_text)))
                                        .child(lang.t("Open ROM")),
                                )
                                .child(
                                    div()
                                        .id("home-add-folder")
                                        .flex()
                                        .items_center()
                                        .gap(px(7.0))
                                        .h(px(36.0))
                                        .px(px(13.0))
                                        .rounded(px(10.0))
                                        .bg(rgb(theme.surface_raised))
                                        .border_1()
                                        .border_color(rgb(theme.border_strong))
                                        .text_color(rgb(theme.text))
                                        .text_size(px(12.0))
                                        .font_family(FONT_SANS)
                                        .font_weight(FontWeight::MEDIUM)
                                        .cursor_pointer()
                                        .hover(|style| style.bg(rgb(theme.surface_hover)))
                                        .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.open_browser(BrowserMode::AddFolder, cx)))
                                        .child(icon_c(icons::FOLDER, 14.0, rgb(theme.text)))
                                        .child(lang.t("Add a folder")),
                                ),
                        ),
                )
                .child(
                    div()
                        .flex()
                        .items_center()
                        .justify_center()
                        .flex_none()
                        .relative()
                        .size(px(132.0))
                        .child(
                            div()
                                .absolute()
                                .top(px(12.0))
                                .left(px(12.0))
                                .size(px(108.0))
                                .rounded(px(30.0))
                                .bg(rgb(theme.accent_soft))
                                .border_1()
                                .border_color(rgb(theme.accent).opacity(0.25)),
                        )
                        .child(
                            div()
                                .relative()
                                .flex()
                                .items_center()
                                .justify_center()
                                .size(px(78.0))
                                .rounded(px(22.0))
                                .bg(rgb(theme.accent))
                                .text_color(rgb(theme.accent_text))
                                .child(icon_c(icons::LOGO, 40.0, rgb(theme.accent_text))),
                        ),
                ),
        );

        // Recent list
        inner = inner.child(
            div()
                .mt(px(28.0))
                .flex()
                .flex_row()
                .items_center()
                .justify_between()
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(8.0))
                        .child(
                            div()
                                .text_size(px(14.5))
                                .font_family(FONT_SANS)
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(rgb(theme.text))
                                .child(lang.t("Continue playing")),
                        )
                        .child(
                            div()
                                .text_size(px(11.5))
                                .font_family(FONT_MONO)
                                .text_color(rgb(theme.text_faint))
                                .child(format!("{}", recent.len())),
                        ),
                )
                .child(
                    div()
                        .id("home-view-library")
                        .flex()
                        .items_center()
                        .gap(px(6.0))
                        .px(px(8.0))
                        .h(px(28.0))
                        .rounded(px(8.0))
                        .cursor_pointer()
                        .text_color(rgb(theme.text_muted))
                        .text_size(px(11.5))
                        .font_family(FONT_SANS)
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
                        .child(icon_c(icons::CHEVRON_RIGHT, 12.0, rgb(theme.text_muted))),
                ),
        );

        if recent.is_empty() {
            inner = inner.child(
                div()
                    .mt(px(12.0))
                    .w_full()
                    .rounded(px(16.0))
                    .border_1()
                    .border_dashed()
                    .border_color(rgb(theme.border_strong))
                    .bg(rgb(theme.surface))
                    .px(px(20.0))
                    .py(px(24.0))
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(14.0))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .size(px(42.0))
                            .rounded(px(12.0))
                            .bg(rgb(theme.surface_hover))
                            .text_color(rgb(theme.text_faint))
                            .child(icon_c(icons::CLOCK, 20.0, rgb(theme.text_faint))),
                    )
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(3.0))
                            .flex_1()
                            .child(
                                div()
                                    .text_size(px(13.0))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(rgb(theme.text))
                                    .child(lang.t("Your recent games will appear here")),
                            )
                            .child(
                                div()
                                    .text_size(px(11.5))
                                    .line_height(relative(1.5))
                                    .font_family(FONT_SANS)
                                    .text_color(rgb(theme.text_muted))
                                    .child(lang.t("Open a ROM to start your first session. Miyu remembers the last few games you played.")),
                            ),
                    ),
            );
        } else {
            let mut list = div()
                .mt(px(12.0))
                .flex()
                .flex_col()
                .w_full()
                .rounded(px(16.0))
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
                    .gap(px(13.0))
                    .h(px(56.0))
                    .px(px(15.0))
                    .w_full()
                    .cursor_pointer()
                    .hover(move |style| style.bg(rgb(hover_bg)))
                    .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                        this.open_rom(path.clone(), window, cx)
                    }))
                    .child(platform_badge(&theme, platform))
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(2.0))
                            .flex_1()
                            .min_w(px(0.0))
                            .child(
                                div()
                                    .text_size(px(13.0))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(rgb(theme.text))
                                    .overflow_hidden()
                                    .text_ellipsis()
                                    .child(title),
                            )
                            .child(
                                div()
                                    .text_size(px(10.5))
                                    .font_family(FONT_MONO)
                                    .text_color(rgb(theme.text_faint))
                                    .overflow_hidden()
                                    .text_ellipsis()
                                    .child(filename),
                            ),
                    )
                    .child(
                        div()
                            .text_size(px(11.0))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_faint))
                            .flex_none()
                            .child(when),
                    )
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .size(px(28.0))
                            .rounded_full()
                            .bg(rgb(theme.surface_hover))
                            .text_color(rgb(theme.text_muted))
                            .child(icon_c(icons::PLAY, 12.0, rgb(theme.text_muted))),
                    );
                if index + 1 < total {
                    row = row.border_b_1().border_color(rgb(theme.border));
                }
                list = list.child(row);
            }
            inner = inner.child(list);
        }

        // Feature strip
        let feature = |icon_path: &'static str, title: &'static str, body: &'static str| {
            div()
                .flex()
                .flex_row()
                .items_center()
                .gap(px(10.0))
                .flex_1()
                .min_w(px(0.0))
                .child(
                    div()
                        .flex()
                        .items_center()
                        .justify_center()
                        .size(px(32.0))
                        .flex_none()
                        .rounded(px(9.0))
                        .bg(rgb(theme.surface))
                        .border_1()
                        .border_color(rgb(theme.border))
                        .text_color(rgb(theme.text_muted))
                        .child(icon_c(icon_path, 15.0, rgb(theme.text_muted))),
                )
                .child(
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(2.0))
                        .min_w(px(0.0))
                        .child(
                            div()
                                .text_size(px(11.5))
                                .font_family(FONT_SANS)
                                .font_weight(FontWeight::MEDIUM)
                                .text_color(rgb(theme.text))
                                .child(title),
                        )
                        .child(
                            div()
                                .text_size(px(10.5))
                                .font_family(FONT_SANS)
                                .text_color(rgb(theme.text_faint))
                                .child(body),
                        ),
                )
        };
        inner = inner.child(
            div()
                .mt(px(26.0))
                .w_full()
                .flex()
                .flex_row()
                .gap(px(18.0))
                .child(feature(
                    icons::MONITOR,
                    lang.t("Pixel-perfect scaling"),
                    lang.t("Crisp nearest-neighbour pixels"),
                ))
                .child(feature(
                    icons::SAVE,
                    lang.t("Three save slots"),
                    lang.t("F5 saves · F9 loads instantly"),
                ))
                .child(feature(
                    icons::KEYBOARD,
                    lang.t("Full keyboard control"),
                    lang.t("Remap every game button in Settings"),
                )),
        );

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
            .px(px(34.0))
            .pt(px(30.0))
            .pb(px(28.0))
            .child(inner)
    }
}
