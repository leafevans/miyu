// SPDX-License-Identifier: MPL-2.0
//! Left navigation sidebar with Open ROM, nav items, recents and core status.

use std::time::Duration;

use gpui::prelude::*;
use gpui::{
    Animation, AnimationExt as _, ClickEvent, Context, FontWeight, IntoElement, ParentElement,
    Styled, Window, div, ease_out_quint, px, rgb,
};

use super::rel_time;
use crate::app::{AppView, Page, SIDEBAR_WIDTH};
use crate::components::{platform_badge, section_label, status_dot};
use crate::i18n;
use crate::icons::{self, icon_c};
use crate::theme::{FONT_MONO, FONT_SANS};

impl AppView {
    pub(crate) fn render_sidebar(
        &mut self,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let theme = self.theme();
        let lang = self.lang;
        let page = self.page;
        let session_path = self.session.as_ref().map(|s| s.info().path.clone());
        let recent = self.recent.clone();

        let open_button = div()
            .id("open-rom-sidebar")
            .flex()
            .items_center()
            .justify_between()
            .h(px(38.0))
            .w_full()
            .px(px(12.0))
            .rounded(px(10.0))
            .bg(rgb(theme.primary))
            .text_color(rgb(theme.primary_text))
            .cursor_pointer()
            .hover(|style| style.bg(rgb(theme.primary_hover)))
            .active(|style| style.opacity(0.88))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                this.open_browser(crate::browser::BrowserMode::OpenRom, cx)
            }))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.0))
                    .child(icon_c(icons::PLUS, 14.0, rgb(theme.primary_text)))
                    .child(
                        div()
                            .text_size(px(12.5))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::SEMIBOLD)
                            .child(lang.t("Open ROM")),
                    ),
            )
            .child(
                div()
                    .text_size(px(9.5))
                    .font_family(FONT_MONO)
                    .opacity(0.48)
                    .child("Ctrl O"),
            );

        let nav_item = |target: Page, label: &'static str, badge: Option<usize>| {
            let active = page == target;
            let fg = if active { theme.text } else { theme.text_muted };
            let hover_bg = theme.surface_hover;
            let active_bg = theme.surface_active;
            let accent = theme.accent;
            // The selected background fades in on its own layer so the label and
            // icon stay crisp while switching pages.
            let highlight = active.then(|| {
                div()
                    .absolute()
                    .inset_0()
                    .rounded(px(8.0))
                    .bg(rgb(active_bg))
                    .with_animation(
                        ("nav-active", target as u64 * 8 + page as u64),
                        Animation::new(Duration::from_millis(180)).with_easing(ease_out_quint()),
                        |el, t| el.opacity(t),
                    )
            });
            div()
                .id(("nav", target as usize))
                .relative()
                .flex()
                .items_center()
                .gap(px(10.0))
                .h(px(34.0))
                .px(px(10.0))
                .rounded(px(8.0))
                .text_color(rgb(fg))
                .cursor_pointer()
                .hover(move |style| style.bg(rgb(hover_bg)))
                .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                    this.go_page(target, window, cx)
                }))
                .when_some(highlight, |this, bg| this.child(bg))
                .child(icon_c(
                    target.icon(),
                    16.0,
                    rgb(if active { accent } else { theme.text_faint }),
                ))
                .child(
                    div()
                        .flex_1()
                        .text_size(px(12.5))
                        .font_family(FONT_SANS)
                        .font_weight(if active {
                            FontWeight::MEDIUM
                        } else {
                            FontWeight::NORMAL
                        })
                        .child(label),
                )
                .when_some(badge, |this, count| {
                    this.child(
                        div()
                            .text_size(px(10.0))
                            .font_family(FONT_MONO)
                            .text_color(rgb(theme.text_faint))
                            .child(format!("{count}")),
                    )
                })
        };

        let mut recent_list = div()
            .id("sidebar-recent")
            .flex()
            .flex_col()
            .gap(px(2.0))
            .flex_1()
            .min_h(px(0.0))
            .overflow_y_scroll()
            .w_full();
        if recent.is_empty() {
            recent_list = recent_list.child(
                div()
                    .px(px(10.0))
                    .py(px(8.0))
                    .text_size(px(11.5))
                    .text_color(rgb(theme.text_faint))
                    .child(lang.t("No recent games yet")),
            );
        } else {
            for (index, entry) in recent.iter().take(6).enumerate() {
                let path = entry.path.clone();
                let is_current = session_path.as_ref().is_some_and(|p| p == &entry.path);
                let title = entry.title.clone();
                let hover_bg = theme.surface_hover;
                let row = div()
                    .id(("recent", index))
                    .flex()
                    .items_center()
                    .gap(px(9.0))
                    .h(px(40.0))
                    .px(px(8.0))
                    .rounded(px(8.0))
                    .cursor_pointer()
                    .hover(move |style| style.bg(rgb(hover_bg)))
                    .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                        this.open_rom(path.clone(), window, cx)
                    }))
                    .child(platform_badge(&theme, entry.platform))
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(2.0))
                            .flex_1()
                            .min_w(px(0.0))
                            .child(
                                div()
                                    .text_size(px(12.0))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(rgb(theme.text))
                                    .overflow_hidden()
                                    .text_ellipsis()
                                    .child(title),
                            )
                            .child(
                                div()
                                    .text_size(px(10.0))
                                    .font_family(FONT_SANS)
                                    .text_color(rgb(theme.text_faint))
                                    .overflow_hidden()
                                    .text_ellipsis()
                                    .child(rel_time(lang, entry.last_played)),
                            ),
                    )
                    .when(is_current, |this| {
                        this.child(status_dot(rgb(theme.accent), 6.0))
                    });
                recent_list = recent_list.child(row);
            }
            if recent.len() > 6 {
                recent_list = recent_list.child(
                    div()
                        .px(px(10.0))
                        .pt(px(4.0))
                        .text_size(px(10.5))
                        .text_color(rgb(theme.text_faint))
                        .child(i18n::more_in_library(lang, recent.len() - 6)),
                );
            }
        }

        let core_badge = match &self.core_info {
            Ok(info) => {
                let version = info.version.clone();
                (
                    theme.success,
                    lang.t("Core ready").to_string(),
                    format!("Miyu {version} · ABI {}", info.abi),
                )
            }
            Err(err) => (
                theme.warning,
                lang.t("Core unavailable").to_string(),
                truncate(err, 42),
            ),
        };

        div()
            .flex()
            .flex_col()
            .w(px(SIDEBAR_WIDTH))
            .h_full()
            .flex_none()
            .bg(rgb(theme.sidebar))
            .border_r_1()
            .border_color(rgb(theme.border))
            .px(px(12.0))
            .pt(px(14.0))
            .pb(px(12.0))
            .gap(px(14.0))
            .child(open_button)
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(2.0))
                    .w_full()
                    .child(section_label(&theme, lang.t("WORKSPACE")))
                    .child(div().h(px(4.0)))
                    .child(nav_item(Page::Play, lang.t("Play"), None))
                    .child(nav_item(
                        Page::Library,
                        lang.t("Library"),
                        if self.library.is_empty() {
                            None
                        } else {
                            Some(self.library.len())
                        },
                    ))
                    .child(nav_item(Page::Settings, lang.t("Settings"), None)),
            )
            .child(
                div()
                    .flex()
                    .flex_col()
                    .flex_1()
                    .min_h(px(0.0))
                    .gap(px(4.0))
                    .w_full()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_between()
                            .px(px(2.0))
                            .child(section_label(&theme, lang.t("RECENT"))),
                    )
                    .child(recent_list),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(9.0))
                    .p(px(10.0))
                    .rounded(px(11.0))
                    .bg(rgb(theme.surface))
                    .border_1()
                    .border_color(rgb(theme.border))
                    .child(status_dot(rgb(core_badge.0), 6.0))
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(2.0))
                            .flex_1()
                            .min_w(px(0.0))
                            .child(
                                div()
                                    .text_size(px(11.5))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(rgb(theme.text))
                                    .child(core_badge.1),
                            )
                            .child(
                                div()
                                    .text_size(px(9.5))
                                    .font_family(FONT_MONO)
                                    .text_color(rgb(theme.text_faint))
                                    .overflow_hidden()
                                    .text_ellipsis()
                                    .child(core_badge.2),
                            ),
                    ),
            )
    }
}

fn truncate(text: &str, max: usize) -> String {
    if text.chars().count() <= max {
        text.to_string()
    } else {
        let shortened: String = text.chars().take(max.saturating_sub(1)).collect();
        format!("{shortened}…")
    }
}
