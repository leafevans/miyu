// SPDX-License-Identifier: MPL-2.0
//! View rendering for the Miyu desktop app.

mod file_browser;
mod home;
mod library;
mod player;
mod settings;
mod sidebar;
mod titlebar;

use gpui::prelude::*;
use gpui::{
    AnyElement, Context, Div, IntoElement, ParentElement, Stateful, Styled, Window, div, px, rgb,
};

use crate::app::{AppView, Page, ToastKind};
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
        div()
            .flex()
            .flex_col()
            .flex_1()
            .min_w(px(0.0))
            .min_h(px(0.0))
            .h_full()
            .child(content)
            .into_any_element()
    }

    pub(crate) fn render_overlay(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        if self.overlay.is_some() {
            Some(self.render_file_browser(window, cx).into_any_element())
        } else {
            None
        }
    }

    pub(crate) fn render_toast(&mut self, _cx: &mut Context<Self>) -> Option<AnyElement> {
        let toast = self.toast.clone()?;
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

pub(crate) fn rel_time(timestamp: u64) -> String {
    let now = crate::app::now_unix();
    let diff = now.saturating_sub(timestamp);
    if diff < 60 {
        "Just now".to_string()
    } else if diff < 3600 {
        format!("{}m ago", diff / 60)
    } else if diff < 86_400 {
        format!("{}h ago", diff / 3600)
    } else if diff < 86_400 * 7 {
        format!("{}d ago", diff / 86_400)
    } else {
        let days = diff / 86_400;
        format!("{}w ago", days / 7)
    }
}
