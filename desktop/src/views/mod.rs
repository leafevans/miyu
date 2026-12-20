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

use gpui::{
    Animation, AnimationExt as _, AnyElement, Context, IntoElement, ParentElement, Styled, Window,
    div, ease_out_quint, px, rgb,
};

use crate::app::{AppView, Page, ToastKind};
use crate::i18n::{self, Lang};
use crate::icons::{self, icon_c};
use crate::theme::FONT_SANS;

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
        // The full-window player owns every pixel of the client area: a fade is
        // welcome, but sliding the stage down 8 px would expose the root canvas at
        // the top edge for a few frames.
        let full_window_player =
            self.page == Page::Play && self.session.is_some() && self.settings.fill_window;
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
                move |el, t| {
                    if full_window_player {
                        el.opacity(t)
                    } else {
                        el.opacity(t).top(px(8.0 * (1.0 - t)))
                    }
                },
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
        // In the full-window player the floating dock occupies the bottom edge:
        // lift the toast above it while the chrome is revealed so it never covers
        // the transport buttons. Keep the familiar corner position otherwise.
        let base_bottom = if self.fill_window_active() && self.player_chrome_shown() {
            146.0
        } else {
            22.0
        };
        let (icon_path, color, bg) = match toast.kind {
            ToastKind::Info => (icons::INFO, theme.text, theme.surface_raised),
            ToastKind::Success => (icons::CHECK, theme.accent, theme.accent_soft),
            ToastKind::Error => (icons::ALERT, theme.danger, theme.danger_soft),
        };
        Some(
            div()
                .absolute()
                .bottom(px(base_bottom))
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
                    move |el, t| el.opacity(t).bottom(px(base_bottom - 8.0 * (1.0 - t))),
                )
                .into_any_element(),
        )
    }
}

pub(crate) fn rel_time(lang: Lang, timestamp: u64) -> String {
    let now = crate::app::now_unix();
    let diff = now.saturating_sub(timestamp);
    i18n::relative_time(lang, diff)
}
