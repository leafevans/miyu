// SPDX-License-Identifier: MPL-2.0
//! Left navigation sidebar with Open ROM, nav items, recents and core status.

use std::time::Duration;

use gpui::prelude::*;
use gpui::{
    Animation, AnimationExt as _, ClickEvent, Context, FontWeight, IntoElement, ParentElement,
    Styled, Window, div, ease_out_quint, px, relative, rgb,
};

use super::rel_time;
use crate::app::{AppView, Page, SIDEBAR_WIDTH};
use crate::browser::BrowserMode;
use crate::components::status_dot;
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

        // Primary action: a tall, confident button. The Ctrl O hint lives on the
        // Home hero CTA instead, so long localised labels (FR/DE/RU) never wrap
        // inside the 204px sidebar column.
        let open_button = div()
            .id("open-rom-sidebar")
            .flex()
            .items_center()
            .gap(px(9.0))
            .h(px(44.0))
            .w_full()
            .px(px(14.0))
            .rounded(px(12.0))
            .bg(rgb(theme.primary))
            .text_color(rgb(theme.primary_text))
            .cursor_pointer()
            .hover(|style| style.bg(rgb(theme.primary_hover)))
            .active(|style| style.opacity(0.88))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                this.open_browser(BrowserMode::OpenRom, cx)
            }))
            .child(icon_c(icons::PLUS, 17.0, rgb(theme.primary_text)))
            .child(
                div()
                    .flex_1()
                    .min_w(px(0.0))
                    .text_size(px(14.0))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(lang.t("Open ROM")),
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
                    .rounded(px(11.0))
                    .bg(rgb(active_bg))
                    .border_1()
                    .border_color(rgb(accent).opacity(0.24))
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
                .gap(px(11.0))
                .h(px(42.0))
                .px(px(11.0))
                .rounded(px(11.0))
                .text_color(rgb(fg))
                .cursor_pointer()
                .hover(move |style| style.bg(rgb(hover_bg)))
                .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                    this.go_page(target, window, cx)
                }))
                .when_some(highlight, |this, bg| this.child(bg))
                .when(active, |this| {
                    this.child(
                        div()
                            .absolute()
                            .left(px(0.0))
                            .top(px(12.0))
                            .bottom(px(12.0))
                            .w(px(3.0))
                            .rounded_full()
                            .bg(rgb(accent)),
                    )
                })
                .child(icon_c(
                    target.icon(),
                    18.0,
                    rgb(if active { accent } else { theme.text_faint }),
                ))
                .child(
                    div()
                        .flex_1()
                        .min_w(px(0.0))
                        .text_size(px(14.5))
                        .font_family(FONT_SANS)
                        .font_weight(if active {
                            FontWeight::SEMIBOLD
                        } else {
                            FontWeight::MEDIUM
                        })
                        .child(label),
                )
                .when_some(badge, |this, count| {
                    this.child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .flex_none()
                            .h(px(24.0))
                            .min_w(px(26.0))
                            .px(px(8.0))
                            .rounded(px(8.0))
                            .bg(rgb(if active { theme.sidebar } else { theme.surface }))
                            .border_1()
                            .border_color(rgb(theme.border))
                            .text_size(px(12.0))
                            .font_family(FONT_MONO)
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(rgb(if active { theme.text } else { theme.text_muted }))
                            .child(format!("{count}")),
                    )
                })
        };

        let section_label = |label: &'static str| {
            div()
                .px(px(11.0))
                .text_size(px(12.0))
                .font_family(FONT_SANS)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(rgb(theme.text_faint))
                .child(label)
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
                    .px(px(11.0))
                    .py(px(10.0))
                    .text_size(px(13.0))
                    .line_height(relative(1.45))
                    .font_family(FONT_SANS)
                    .text_color(rgb(theme.text_faint))
                    .child(lang.t("No recent games yet")),
            );
        } else {
            for (index, entry) in recent.iter().take(6).enumerate() {
                let path = entry.path.clone();
                let is_current = session_path.as_ref().is_some_and(|p| p == &entry.path);
                let title = entry.title.clone();
                let hover_bg = theme.surface_hover;
                let (fg, bg) = theme.platform_tint(entry.platform);
                let row = div()
                    .id(("recent", index))
                    .flex()
                    .items_center()
                    .gap(px(10.0))
                    .h(px(50.0))
                    .px(px(8.0))
                    .rounded(px(10.0))
                    .cursor_pointer()
                    .hover(move |style| style.bg(rgb(hover_bg)))
                    .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                        this.open_rom(path.clone(), window, cx)
                    }))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .flex_none()
                            .w(px(38.0))
                            .h(px(28.0))
                            .rounded(px(8.0))
                            .bg(bg)
                            .border_1()
                            .border_color(fg.opacity(0.22))
                            .text_color(fg)
                            .font_family(FONT_MONO)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_size(px(12.0))
                            .child(entry.platform.short()),
                    )
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(1.0))
                            .flex_1()
                            .min_w(px(0.0))
                            .child(
                                div()
                                    .text_size(px(13.5))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .text_color(rgb(theme.text))
                                    .overflow_hidden()
                                    .text_ellipsis()
                                    .child(title),
                            )
                            .child(
                                div()
                                    .text_size(px(12.0))
                                    .font_family(FONT_SANS)
                                    .text_color(rgb(theme.text_faint))
                                    .overflow_hidden()
                                    .text_ellipsis()
                                    .child(rel_time(lang, entry.last_played)),
                            ),
                    )
                    .when(is_current, |this| {
                        this.child(
                            div()
                                .flex()
                                .items_center()
                                .justify_center()
                                .flex_none()
                                .size(px(18.0))
                                .rounded_full()
                                .bg(rgb(theme.accent).opacity(0.16))
                                .child(status_dot(rgb(theme.accent), 6.0)),
                        )
                    });
                recent_list = recent_list.child(row);
            }
            if recent.len() > 6 {
                recent_list = recent_list.child(
                    div()
                        .px(px(11.0))
                        .pt(px(6.0))
                        .text_size(px(12.5))
                        .font_family(FONT_SANS)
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
                    true,
                )
            }
            Err(err) => (
                theme.warning,
                lang.t("Core unavailable").to_string(),
                truncate(err, 42),
                false,
            ),
        };
        let core_tint = if core_badge.3 {
            theme.success
        } else {
            theme.warning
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
            .px(px(14.0))
            .pt(px(16.0))
            .pb(px(14.0))
            .gap(px(14.0))
            .child(open_button)
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(4.0))
                    .w_full()
                    .child(section_label(lang.t("WORKSPACE")))
                    .child(div().h(px(2.0)))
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
                            .pb(px(2.0))
                            .child(section_label(lang.t("RECENT"))),
                    )
                    .child(recent_list),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(10.0))
                    .p(px(10.0))
                    .rounded(px(14.0))
                    .bg(rgb(theme.surface))
                    .border_1()
                    .border_color(rgb(theme.border))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .size(px(30.0))
                            .flex_none()
                            .rounded(px(9.0))
                            .bg(rgb(core_tint).opacity(0.14))
                            .child(status_dot(rgb(core_badge.0), 7.0)),
                    )
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(1.0))
                            .flex_1()
                            .min_w(px(0.0))
                            .child(
                                div()
                                    .text_size(px(13.5))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .text_color(rgb(theme.text))
                                    .overflow_hidden()
                                    .text_ellipsis()
                                    .child(core_badge.1),
                            )
                            .child(
                                div()
                                    .text_size(px(12.0))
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
