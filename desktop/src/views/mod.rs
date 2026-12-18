// SPDX-License-Identifier: MPL-2.0
//! View rendering for the Miyu desktop app.

use std::time::Duration;

mod file_browser;
mod home;
mod library;
mod player;
mod settings;
mod sidebar;
mod titlebar;

use gpui::prelude::*;
use gpui::{
    Animation, AnimationExt as _, AnyElement, Context, Div, IntoElement, ParentElement, Stateful,
    Styled, Window, div, ease_out_quint, px, rgb,
};

use crate::app::{AppView, Page, ToastKind};
use crate::i18n::{self, Lang};
use crate::icons::{self, icon_c};
use crate::theme::{FONT_SANS, Theme};

impl AppView {
    pub(crate) fn render_main(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let content = match self.page {
            Page::Play => {
                if self.session.is_some() {
                    self.render_player(window, cx).into_any_element()
                } else {
                    self.render_home(window, cx).into_any_element()
                }
            }
            Page::Library => self.render_library(window, cx).into_any_element(),
            Page::Settings => self.render_settings(window, cx).into_any_element(),
        };
        // A short fade/slide plays whenever the page, theme, language or session
        // presence changes, so navigation and theme switches never jump abruptly.
        let anim_key = (self.page as u64)
            | (u64::from(self.theme.dark) << 2)
            | (u64::from(self.session.is_some()) << 3)
            | ((self.lang as u64) << 4);
        div()
            .flex()
            .flex_col()
            .flex_1()
            .min_w(px(0.0))
            .min_h(px(0.0))
            .h_full()
            .relative()
            .child(content)
            .with_animation(
                ("page-content", anim_key),
                Animation::new(Duration::from_millis(220)).with_easing(ease_out_quint()),
                |el, t| el.opacity(t).top(px(8.0 * (1.0 - t))),
            )
            .into_any_element()
    }

    pub(crate) fn render_overlay(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        if self.overlay.is_some() {
            let overlay = self.render_file_browser(window, cx).into_any_element();
            Some(
                div()
                    .absolute()
                    .inset_0()
                    .child(overlay)
                    .with_animation(
                        "browser-overlay",
                        Animation::new(Duration::from_millis(180)).with_easing(ease_out_quint()),
                        |el, t| el.opacity(t),
                    )
                    .into_any_element(),
            )
        } else {
            None
        }
    }

    pub(crate) fn render_toast(&mut self, _cx: &mut Context<Self>) -> Option<AnyElement> {
        let toast = self.toast.clone()?;
        let toast_seq = self.toast_seq;
        let theme = self.theme();
        let (icon_path, color, bg) = match toast.kind {
            ToastKind::Info => (icons::INFO, theme.text, theme.surface_raised),
            ToastKind::Success => (icons::CHECK, theme.accent, theme.accent_soft),
            ToastKind::Error => (icons::ALERT, theme.danger, theme.danger_soft),
        };
        Some(
            div()
                .absolute()
                .bottom(px(22.0))
                .right(px(24.0))
                .flex()
                .justify_end()
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(8.0))
                        .h(px(38.0))
                        .px(px(14.0))
                        .rounded_full()
                        .bg(rgb(bg))
                        .border_1()
                        .border_color(rgb(theme.border_strong))
                        .shadow(theme.popover_shadow())
                        .text_color(rgb(color))
                        .child(icon_c(icon_path, 14.0, rgb(color)))
                        .child(
                            div()
                                .text_size(px(12.5))
                                .font_family(FONT_SANS)
                                .font_weight(gpui::FontWeight::MEDIUM)
                                .child(toast.message),
                        ),
                )
                .with_animation(
                    ("toast", toast_seq),
                    Animation::new(Duration::from_millis(200)).with_easing(ease_out_quint()),
                    |el, t| el.opacity(t).bottom(px(22.0 - 8.0 * (1.0 - t))),
                )
                .into_any_element(),
        )
    }
}

/// A compact icon button for window controls and toolbars.
pub(crate) fn icon_button(
    id: impl Into<gpui::ElementId>,
    path: &'static str,
    size: f32,
    theme: &Theme,
) -> Stateful<Div> {
    let hover_bg = theme.surface_hover;
    let hover_fg = theme.text;
    let base_fg = theme.text_muted;
    div()
        .id(id)
        .flex()
        .items_center()
        .justify_center()
        .size(px(size))
        .flex_none()
        .rounded(px(7.0))
        .text_color(rgb(base_fg))
        .cursor_pointer()
        .hover(move |style| style.bg(rgb(hover_bg)).text_color(rgb(hover_fg)))
        .active(|style| style.opacity(0.7))
        .child(icon_c(path, 15.0, rgb(base_fg)))
}

pub(crate) fn rel_time(lang: Lang, timestamp: u64) -> String {
    let now = crate::app::now_unix();
    let diff = now.saturating_sub(timestamp);
    i18n::relative_time(lang, diff)
}
